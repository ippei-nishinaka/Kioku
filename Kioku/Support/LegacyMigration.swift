import AppKit

/// 旧名 Shotter（Bundle ID `com.ippei.Shotter`）のデータを Kioku へ引き継ぐ (Issue #30)。
///
/// Bundle ID が変わると、設定・履歴・声紋・ログイン項目・Copilot のログイン状態が
/// 別のアプリのものとして扱われ、何もしなければ空の状態で始まってしまう。
/// 初回起動時に一度だけ、旧アプリの場所から新しい場所へ移す。
/// 画面収録とマイクの許可だけは macOS が Bundle ID ごとに管理しているため、引き継げない（取り直しになる）。
@MainActor
enum LegacyMigration {

    static let legacyBundleID = "com.ippei.Shotter"
    static let legacyName = "Shotter"
    static let bundleID = "com.ippei.Kioku"
    static let name = "Kioku"

    /// 引き継ぎを終えた印。新しい設定のほうに残す。
    private static let doneKey = "migratedFromShotter"

    struct Report {
        /// 移したもの（ログ用）。
        var moved: [String] = []
        /// 引き継いだ設定のキーの数。
        var defaultsCopied = 0
        /// 旧アプリでログイン時の自動起動が有効だったか。
        var loginItemWasEnabled = false
    }

    /// 起動の最初に呼ぶ。設定や履歴に触れる前でないといけない。
    static func runIfNeeded() {
        #if DEBUG
        // 検証用の起動（--debug-…）で本物のデータを動かさない。
        if CommandLine.arguments.contains(where: { $0.hasPrefix("--debug-") }) { return }
        #endif
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: doneKey) else { return }

        guard stopLegacyAppIfRunning() else { exit(0) }

        let legacyDefaults = defaults.persistentDomain(forName: legacyBundleID) ?? [:]
        let report = migrate(
            home: FileManager.default.homeDirectoryForCurrentUser,
            legacyDefaults: legacyDefaults,
            into: defaults
        )
        if report.loginItemWasEnabled {
            try? LoginItemManager.setEnabled(true)
        }
        defaults.set(true, forKey: doneKey)
        #if DEBUG
        DebugSupport.log("Shotter からの引き継ぎ: 設定 \(report.defaultsCopied) 件, 移動 \(report.moved)")
        #endif
    }

    /// 旧アプリが動いたままだと、履歴を移している最中に書き込まれてしまう。
    /// 終了してよいか聞き、終了できたら true。やめたら false（Kioku を終了する）。
    private static func stopLegacyAppIfRunning() -> Bool {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: legacyBundleID)
        guard !running.isEmpty else { return true }

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "\(legacyName) が起動しています"
        alert.informativeText = "\(legacyName) は \(name) に名前が変わりました。"
            + "設定と履歴を \(name) に引き継ぐため、\(legacyName) を終了します。"
        alert.addButton(withTitle: "\(legacyName) を終了して続ける")
        alert.addButton(withTitle: "\(name) を終了")
        guard alert.runModal() == .alertFirstButtonReturn else { return false }

        running.forEach { $0.terminate() }
        // 収録中なら保存が終わるまで待つ。終了を確かめるダイアログで止められたら諦める。
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline, running.contains(where: { !$0.isTerminated }) {
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        guard running.allSatisfy(\.isTerminated) else {
            let failed = NSAlert()
            failed.messageText = "\(legacyName) を終了できませんでした"
            failed.informativeText = "\(legacyName) を終了してから、もう一度 \(name) を開いてください。"
            failed.runModal()
            return false
        }
        return true
    }

    /// 実際の引き継ぎ。`home` と設定の入れ物を差し替えて検証できるよう、外から渡す。
    @discardableResult
    static func migrate(home: URL, legacyDefaults: [String: Any], into defaults: UserDefaults) -> Report {
        var report = Report()
        let library = home.appendingPathComponent("Library", isDirectory: true)

        // 履歴・声紋（Application Support）と、履歴を残さない設定のときの動画（~/Movies）。
        let support = library.appendingPathComponent("Application Support", isDirectory: true)
        let movies = home.appendingPathComponent("Movies", isDirectory: true)
        let pathPairs: [(URL, URL)] = [
            (support.appendingPathComponent(legacyName, isDirectory: true),
             support.appendingPathComponent(name, isDirectory: true)),
            (movies.appendingPathComponent(legacyName, isDirectory: true),
             movies.appendingPathComponent(name, isDirectory: true)),
            // Copilot（WKWebView）のログイン状態と Cookie。
            (library.appendingPathComponent("WebKit/\(legacyBundleID)", isDirectory: true),
             library.appendingPathComponent("WebKit/\(bundleID)", isDirectory: true)),
            (library.appendingPathComponent("HTTPStorages/\(legacyBundleID)", isDirectory: true),
             library.appendingPathComponent("HTTPStorages/\(bundleID)", isDirectory: true)),
            (library.appendingPathComponent("HTTPStorages/\(legacyBundleID).binarycookies"),
             library.appendingPathComponent("HTTPStorages/\(bundleID).binarycookies")),
        ]
        for (source, destination) in pathPairs where mergeMove(from: source, to: destination) {
            report.moved.append(source.path.replacingOccurrences(of: home.path, with: "~"))
        }

        // 設定。新しいほうにすでにある値は上書きしない。
        // 保存先などのパスが旧フォルダの中を指していたら、移した先に書き換える。
        let rewrites = pathPairs.prefix(2).map { ($0.0.path, $0.1.path) }
        for (key, value) in legacyDefaults where defaults.object(forKey: key) == nil {
            var value = value
            if let path = value as? String {
                for (old, new) in rewrites where path == old || path.hasPrefix(old + "/") {
                    value = new + path.dropFirst(old.count)
                }
            }
            defaults.set(value, forKey: key)
            report.defaultsCopied += 1
        }

        // ログイン時の自動起動。旧アプリを指す LaunchAgent は消し、新しいものは呼び出し側で作る。
        let legacyAgent = library.appendingPathComponent("LaunchAgents/\(legacyBundleID).launchatlogin.plist")
        if FileManager.default.fileExists(atPath: legacyAgent.path) {
            try? FileManager.default.removeItem(at: legacyAgent)
            report.loginItemWasEnabled = true
        }
        return report
    }

    /// `source` を `destination` へ移す。`destination` がすでにあれば、無いものだけを中へ移す
    /// （同じ名前のものは新しいほうを残す）。空になった `source` は消す。何か移したら true。
    @discardableResult
    static func mergeMove(from source: URL, to destination: URL) -> Bool {
        let fileManager = FileManager.default
        var sourceIsDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: source.path, isDirectory: &sourceIsDirectory) else { return false }

        var destinationIsDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: destination.path, isDirectory: &destinationIsDirectory) else {
            try? fileManager.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            return (try? fileManager.moveItem(at: source, to: destination)) != nil
        }
        guard sourceIsDirectory.boolValue, destinationIsDirectory.boolValue else { return false }

        var movedAny = false
        let children = (try? fileManager.contentsOfDirectory(atPath: source.path)) ?? []
        for child in children {
            let isDirectory = (try? source.appendingPathComponent(child).resourceValues(forKeys: [.isDirectoryKey]))?
                .isDirectory ?? false
            if mergeMove(
                from: source.appendingPathComponent(child, isDirectory: isDirectory),
                to: destination.appendingPathComponent(child, isDirectory: isDirectory)
            ) {
                movedAny = true
            }
        }
        if (try? fileManager.contentsOfDirectory(atPath: source.path))?.isEmpty == true {
            try? fileManager.removeItem(at: source)
        }
        return movedAny
    }
}
