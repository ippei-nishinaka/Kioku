#if DEBUG
import AppKit

extension DebugSupport {

    /// `--debug-migration` で、旧名 Shotter のデータを Kiroku へ引き継げるかを確かめる (Issue #30)。
    /// 一時フォルダをホームに見立て、設定も使い捨ての入れ物で行うので、本物のデータには触れない。
    @MainActor
    static func checkLegacyMigrationAndQuit() {
        let fileManager = FileManager.default
        var failures = 0
        func check(_ label: String, _ passed: Bool) {
            log("  \(passed ? "✓" : "✗") \(label)")
            if !passed { failures += 1 }
        }
        func write(_ text: String, to url: URL) {
            try? fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? text.write(to: url, atomically: true, encoding: .utf8)
        }
        func read(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }

        let home = fileManager.temporaryDirectory.appendingPathComponent("KirokuMigrationTest-\(UUID().uuidString)", isDirectory: true)
        let library = home.appendingPathComponent("Library", isDirectory: true)
        let oldSupport = library.appendingPathComponent("Application Support/Shotter", isDirectory: true)
        let newSupport = library.appendingPathComponent("Application Support/Kiroku", isDirectory: true)
        let oldMovies = home.appendingPathComponent("Movies/Shotter", isDirectory: true)
        let newMovies = home.appendingPathComponent("Movies/Kiroku", isDirectory: true)
        let oldAgent = library.appendingPathComponent("LaunchAgents/com.ippei.Shotter.launchatlogin.plist")
        let suiteName = "com.ippei.Kiroku.migration-test-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else { exit(1) }

        // 旧アプリの状態を作る。
        write("image", to: oldSupport.appendingPathComponent("History/Shotter-20261201-101010-000.png"))
        write("sidecar", to: oldSupport.appendingPathComponent("History/Shotter-20261201-101010-000.json"))
        write("hidden", to: oldSupport.appendingPathComponent("History/.recording/partial.mov"))
        write("[]", to: oldSupport.appendingPathComponent("Voiceprints.json"))
        write("voice", to: oldSupport.appendingPathComponent("VoiceSamples/a.wav"))
        write("movie", to: oldMovies.appendingPathComponent("Shotter-20261201-101010-000.mov"))
        write("web", to: library.appendingPathComponent("WebKit/com.ippei.Shotter/WebsiteData/cookie"))
        write("cookies", to: library.appendingPathComponent("HTTPStorages/com.ippei.Shotter.binarycookies"))
        write("<plist/>", to: oldAgent)
        let legacyDefaults: [String: Any] = [
            "historyRetention": "twoWeeks",
            "lineWidth": 7.5,
            "imageSaveDirectory": oldSupport.appendingPathComponent("History").path,
            "videoSaveDirectory": "/Volumes/External/Recordings",
            "alreadySet": "old",
        ]
        defaults.set("new", forKey: "alreadySet")

        log("1回目: 新しい側に何もない状態から")
        let report = LegacyMigration.migrate(home: home, legacyDefaults: legacyDefaults, into: defaults)
        check("履歴の画像が移った", read(newSupport.appendingPathComponent("History/Shotter-20261201-101010-000.png")) == "image")
        check("注釈のサイドカーが移った", read(newSupport.appendingPathComponent("History/Shotter-20261201-101010-000.json")) == "sidecar")
        check("隠しフォルダ（収録中のファイル）も移った", read(newSupport.appendingPathComponent("History/.recording/partial.mov")) == "hidden")
        check("声紋が移った", read(newSupport.appendingPathComponent("Voiceprints.json")) == "[]"
            && read(newSupport.appendingPathComponent("VoiceSamples/a.wav")) == "voice")
        check("旧 Application Support/Shotter は無くなった", !fileManager.fileExists(atPath: oldSupport.path))
        check("~/Movies/Shotter の動画が ~/Movies/Kiroku に移った", read(newMovies.appendingPathComponent("Shotter-20261201-101010-000.mov")) == "movie"
            && !fileManager.fileExists(atPath: oldMovies.path))
        check("Copilot のログイン状態（WebKit）が移った", read(library.appendingPathComponent("WebKit/com.ippei.Kiroku/WebsiteData/cookie")) == "web")
        check("Cookie が移った", read(library.appendingPathComponent("HTTPStorages/com.ippei.Kiroku.binarycookies")) == "cookies")
        check("設定を引き継いだ", defaults.string(forKey: "historyRetention") == "twoWeeks" && defaults.double(forKey: "lineWidth") == 7.5)
        check("旧フォルダを指す保存先は新しいフォルダに書き換えた",
              defaults.string(forKey: "imageSaveDirectory") == newSupport.appendingPathComponent("History").path)
        check("外付けディスクなど別の場所の保存先はそのまま", defaults.string(forKey: "videoSaveDirectory") == "/Volumes/External/Recordings")
        check("新しい側にあった設定は旧アプリの値で上書きする", defaults.string(forKey: "alreadySet") == "old")
        check("引き継いだ設定は 5 件", report.defaultsCopied == 5)
        check("旧ログイン項目を消し、有効だったことを返す", report.loginItemWasEnabled && !fileManager.fileExists(atPath: oldAgent.path))

        log("2回目: 新しい側にもデータがある状態で、旧フォルダが残っていた場合")
        write("old-only", to: oldSupport.appendingPathComponent("History/Shotter-20261202-090000-000.png"))
        write("old-dup", to: oldSupport.appendingPathComponent("Voiceprints.json"))
        let second = LegacyMigration.migrate(home: home, legacyDefaults: [:], into: defaults)
        check("新しい側に無いファイルだけ移した", read(newSupport.appendingPathComponent("History/Shotter-20261202-090000-000.png")) == "old-only")
        check("同じ名前のファイルは新しい側を残す", read(newSupport.appendingPathComponent("Voiceprints.json")) == "[]")
        check("移せなかったファイルは旧フォルダに残す", read(oldSupport.appendingPathComponent("Voiceprints.json")) == "old-dup")
        check("ログイン項目が無ければ有効にしない", !second.loginItemWasEnabled)

        log("3回目: 旧アプリのデータが何もない場合")
        let empty = fileManager.temporaryDirectory.appendingPathComponent("KirokuMigrationEmpty-\(UUID().uuidString)", isDirectory: true)
        let third = LegacyMigration.migrate(home: empty, legacyDefaults: [:], into: defaults)
        check("何も移さず、フォルダも作らない", third.moved.isEmpty && !fileManager.fileExists(atPath: empty.path))

        check("旧名で自動につけた履歴のファイル名は、利用者がつけた名前として扱わない",
              HistoryItem.isAutomaticName("Shotter-20261201-101010-000") && HistoryItem.isAutomaticName("Kiroku-20261201-101010-000")
              && !HistoryItem.isAutomaticName("打ち合わせ"))

        defaults.removePersistentDomain(forName: suiteName)
        defaults.synchronize()
        CFPreferencesAppSynchronize(suiteName as CFString)
        try? fileManager.removeItem(at: fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences/\(suiteName).plist"))
        try? fileManager.removeItem(at: home)
        log(failures == 0 ? "結果: すべて成功" : "結果: \(failures) 件失敗")
        exit(failures == 0 ? 0 : 1)
    }
}
#endif
