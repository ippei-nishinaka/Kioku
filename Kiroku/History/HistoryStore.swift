import AppKit
import AVFoundation
import ImageIO
import UniformTypeIdentifiers

/// 履歴に入っているものの種類。保持期間も種類ごとに分かれている。
enum HistoryItemKind {
    case image
    case video

    @MainActor var retention: HistoryRetention {
        switch self {
        case .image: return Preferences.historyRetention
        case .video: return Preferences.videoHistoryRetention
        }
    }
}

/// 収録した動画の情報。読み込みのたびに動画を開かずに済むよう、サイドカーの JSON に置いておく。
struct RecordingInfo: Codable {
    var duration: TimeInterval
    var pixelWidth: Int
    var pixelHeight: Int
    var hasSystemAudio: Bool
    var hasMicrophone: Bool
    /// 1 ポイントあたりのピクセル数。注釈の太さなどを画面の見た目に合わせるのに使う。
    /// 古いファイルや、落ちたあと復旧したファイルには無い。
    var pointScale: Double?
}

/// 履歴 1 件分。
struct HistoryItem: Identifiable, Equatable {
    let url: URL
    let date: Date
    let pixelSize: CGSize?
    var kind: HistoryItemKind = .image
    /// 動画の長さ（秒）。
    var duration: TimeInterval?
    var fileSize: Int64?
    /// 文字起こし済みの動画か。
    var hasTranscript = false

    var id: String { url.lastPathComponent }

    /// 一覧に出す名前。名前を変えたものはその名前、そのままのものは撮った日時。
    var displayName: String {
        customName ?? dateText
    }

    var dateText: String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ja_JP")
        formatter.dateFormat = "M月d日(E) HH:mm"
        return formatter.string(from: date)
    }

    /// 利用者がつけた名前（拡張子なし）。自動でつけた `Kiroku-日時` のままなら nil。
    /// 旧名 Shotter のころに保存した `Shotter-日時` も自動の名前として扱う。
    var customName: String? {
        let base = url.deletingPathExtension().lastPathComponent
        return Self.isAutomaticName(base) ? nil : base
    }

    /// 保存のときに自動でつけた名前（`Kiroku-日時` か旧名の `Shotter-日時`）か。
    static func isAutomaticName(_ base: String) -> Bool {
        base.range(of: #"^(Kiroku|Shotter)-\d{8}-\d{6}-\d{3}$"#, options: .regularExpression) != nil
    }

    /// 名前の欄に最初に入れておく文字（拡張子なし）。
    var baseName: String {
        url.deletingPathExtension().lastPathComponent
    }

    var sizeDescription: String {
        var parts: [String] = []
        if let pixelSize { parts.append("\(Int(pixelSize.width)) × \(Int(pixelSize.height))") }
        if kind == .video, let fileSize {
            parts.append(ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file))
        }
        return parts.joined(separator: "・")
    }
}

/// 撮影した画像と収録した動画を保存しておく履歴。
///
/// 保存先は既定で `~/Library/Application Support/Kiroku/History/`。設定で画像・動画それぞれ変えられる。
/// 保持期間（画像と動画で別々）を過ぎたファイルは**実ファイルごと削除**する。
@MainActor
final class HistoryStore: ObservableObject {

    static let shared = HistoryStore()

    @Published private(set) var items: [HistoryItem] = []

    /// サムネイルを描き直してほしいときに増やす（動画に注釈を付けたときなど）。一覧が見て再描画する。
    @Published private(set) var thumbnailRevision = 0

    private let fileManager = FileManager.default
    private var thumbnailCache: [String: NSImage] = [:]
    /// 検索用の文字起こしの本文（動画のパスごと）。検索するたびに JSON を読まないよう、一度読んだら覚えておく。
    private var transcriptTextCache: [String: String] = [:]

    private init() {}

    /// 既定の保存先。無ければ作る。
    var defaultDirectory: URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        let url = base
            .appendingPathComponent("Kiroku", isDirectory: true)
            .appendingPathComponent("History", isDirectory: true)

        if !fileManager.fileExists(atPath: url.path) {
            try? fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        }
        return url
    }

    /// 画像の保存先。設定で変えていればそこ。
    var imageDirectory: URL { directory(for: .image) }

    /// 動画の保存先。設定で変えていればそこ。
    var videoDirectory: URL { directory(for: .video) }

    /// 設定で選んだフォルダが見つからない（外付けディスクを外したなど）ときは、既定の場所を使う。
    func directory(for kind: HistoryItemKind) -> URL {
        if let custom = Preferences.saveDirectory(for: kind), Self.isExistingDirectory(custom) {
            return custom
        }
        return defaultDirectory
    }

    private static func isExistingDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    /// 収録中のファイルを置く場所。隠しフォルダなので一覧には出ない。
    /// 止めたときの移動が一瞬で済むよう、動画の保存先と同じボリュームに置く。
    private var recordingsDirectory: URL {
        recordingsDirectory(in: videoDirectory)
    }

    private func recordingsDirectory(in base: URL) -> URL {
        let url = base.appendingPathComponent(".recording", isDirectory: true)
        if !fileManager.fileExists(atPath: url.path) {
            try? fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        }
        return url
    }

    /// 動画の履歴を「保存しない」にしているときの保存先（~/Movies/Kiroku）。
    private var moviesDirectory: URL {
        let base = fileManager.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Movies")
        let url = base.appendingPathComponent("Kiroku", isDirectory: true)
        if !fileManager.fileExists(atPath: url.path) {
            try? fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        }
        return url
    }

    /// 動画の保存先があるボリュームの空き容量（バイト）。収録を始める前の確認に使う。
    var availableDiskSpace: Int64? {
        let values = try? videoDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    /// 一覧にあるファイルの合計サイズ。
    var totalFileSize: Int64 {
        items.compactMap(\.fileSize).reduce(0, +)
    }

    // MARK: - 保存

    /// 撮影した画像を履歴へ保存する。設定が「保存しない」なら何もしない。
    @discardableResult
    func save(_ image: CGImage, date: Date = Date()) -> URL? {
        guard Preferences.historyRetention.keepsHistory else { return nil }
        guard let data = ImageExporter.data(from: image, format: .png, jpegQuality: 1) else {
            return nil
        }

        let url = imageDirectory.appendingPathComponent(fileName(for: date, extension: "png"))
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            return nil
        }

        reload()
        return url
    }

    // MARK: - 動画

    /// 収録中に書き込むファイルの場所。止めたら `storeRecording` で履歴へ移す。
    func temporaryRecordingURL(for date: Date) -> URL {
        recordingsDirectory.appendingPathComponent(fileName(for: date, extension: "mov"))
    }

    /// 書き終えた収録ファイルを履歴へ移す。
    /// 動画の履歴を「保存しない」にしている場合は ~/Movies/Kiroku へ移す。
    /// - Parameter title: 会議の収録なら会議名。`YYMMDDHHMMSS 会議名.mov` の名前にする。
    /// - Returns: 移した先。
    func storeRecording(
        _ result: RecordingWriterResult,
        hasSystemAudio: Bool,
        hasMicrophone: Bool,
        pointScale: CGFloat? = nil,
        date: Date,
        title: String? = nil
    ) async throws -> URL {
        let info = RecordingInfo(
            duration: result.duration,
            pixelWidth: Int(result.pixelSize.width),
            pixelHeight: Int(result.pixelSize.height),
            hasSystemAudio: hasSystemAudio,
            hasMicrophone: hasMicrophone,
            pointScale: pointScale.map(Double.init)
        )
        return try await storeRecordingFile(at: result.url, info: info, poster: result.poster, date: date, title: title)
    }

    private func storeRecordingFile(
        at source: URL,
        info: RecordingInfo?,
        poster: CGImage?,
        date: Date,
        title: String? = nil
    ) async throws -> URL {
        let folder = Preferences.videoHistoryRetention.keepsHistory ? videoDirectory : moviesDirectory
        let destination = title.flatMap { meetingRecordingURL(in: folder, date: date, title: $0) }
            ?? folder.appendingPathComponent(fileName(for: date, extension: "mov"))

        guard Preferences.videoHistoryRetention.keepsHistory else {
            try await Self.moveInBackground(source, to: destination)
            return destination
        }

        try await Self.moveInBackground(source, to: destination)

        if let info, let data = try? JSONEncoder().encode(info) {
            try? data.write(to: recordingInfoURL(for: destination), options: .atomic)
        }
        if let poster, let data = ImageExporter.data(from: poster, format: .jpeg, jpegQuality: 0.8) {
            try? data.write(to: posterURL(for: destination), options: .atomic)
        }

        reload()
        return destination
    }

    /// 前回、収録中にアプリが落ちた場合に残ったファイルを履歴へ移す。
    /// 10 秒ごとにフラグメントとして書き出しているので、落ちる直前までは再生できる。
    func recoverInterruptedRecordings() async {
        // 保存先を変えたあとでも拾えるよう、既定の場所と今の保存先の両方を見る。
        let folders = Self.unique([recordingsDirectory, recordingsDirectory(in: defaultDirectory)])
        let leftovers = folders.flatMap { folder in
            ((try? fileManager.contentsOfDirectory(
                at: folder,
                includingPropertiesForKeys: [.creationDateKey],
                options: [.skipsHiddenFiles]
            )) ?? []).filter { $0.pathExtension.lowercased() == "mov" }
        }

        for url in leftovers {
            let date = (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? Date()
            let (info, poster) = await Self.inspectRecording(at: url)
            _ = try? await storeRecordingFile(at: url, info: info, poster: poster, date: date)
        }
    }

    /// 別のディスクへの移動はコピーになり、数 GB の動画だと時間がかかるので、画面を止めないよう裏で行う。
    private static func moveInBackground(_ source: URL, to destination: URL) async throws {
        try await Task.detached(priority: .userInitiated) {
            try FileManager.default.moveItem(at: source, to: destination)
        }.value
    }

    /// 履歴に並べる動画の拡張子。収録したものは .mov、外から取り込んだものは元の形式のまま。
    static let videoExtensions: Set<String> = ["mov", "mp4", "m4v"]

    /// 外から開いた動画（BTT や Finder の「このアプリで開く」）を履歴へ取り込む。
    /// 元のファイルには手を付けず、コピーしたものを編集する。動画の履歴を「保存しない」にしている
    /// 場合だけは、コピーせずに元のファイルをそのまま開く。
    /// - Returns: エディタで開くファイル。
    func importVideo(at source: URL, date: Date = Date()) async throws -> URL {
        guard Preferences.videoHistoryRetention.keepsHistory else { return source }

        let ext = source.pathExtension.lowercased()
        let destination = videoDirectory.appendingPathComponent(
            fileName(for: date, extension: Self.videoExtensions.contains(ext) ? ext : "mov")
        )
        try await Task.detached(priority: .userInitiated) {
            try FileManager.default.copyItem(at: source, to: destination)
        }.value

        let (info, poster) = await Self.inspectRecording(at: destination)
        if let info, let data = try? JSONEncoder().encode(info) {
            try? data.write(to: recordingInfoURL(for: destination), options: .atomic)
        }
        if let poster, let data = ImageExporter.data(from: poster, format: .jpeg, jpegQuality: 0.8) {
            try? data.write(to: posterURL(for: destination), options: .atomic)
        }
        reload()
        return destination
    }

    // MARK: - 保存先の変更

    /// 今の保存先にあるその種類のファイルの数。保存先を変えるときに「移動しますか」と聞くのに使う。
    func itemCount(of kind: HistoryItemKind) -> Int {
        reload()
        return items.filter { $0.kind == kind }.count
    }

    /// その種類のファイルを、注釈などのサイドカーごと新しいフォルダへ移す。
    /// - Returns: 移せた件数と、移せなかった件数（同じ名前のファイルが既にあるなど）。
    func moveItems(of kind: HistoryItemKind, to destination: URL) async -> (moved: Int, failed: Int) {
        reload()
        let targets = items.filter { $0.kind == kind && $0.url.deletingLastPathComponent().standardizedFileURL != destination.standardizedFileURL }
        var moved = 0
        var failed = 0

        for item in targets {
            let files = [item.url] + sidecarURLs(for: item).filter { fileManager.fileExists(atPath: $0.path) }
            do {
                for file in files {
                    try await Self.moveInBackground(file, to: destination.appendingPathComponent(file.lastPathComponent))
                }
                moved += 1
            } catch {
                failed += 1
            }
            thumbnailCache[item.id] = nil
        }

        reload()
        return (moved, failed)
    }

    // MARK: - 名前の変更

    enum RenameError: LocalizedError {
        case emptyName
        case alreadyExists(String)
        case inUse

        var errorDescription: String? {
            switch self {
            case .emptyName:
                return "名前が空です。"
            case .alreadyExists(let name):
                return "「\(name)」という名前のファイルがすでにあります。別の名前にしてください。"
            case .inUse:
                return "エディタか文字起こしのウィンドウで開いているか、文字起こしの途中です。閉じてから（終わってから）名前を変えてください。"
            }
        }
    }

    /// ファイル名として使えない文字を置き換え、末尾の拡張子を外す。
    static func sanitizedName(_ name: String, extension pathExtension: String) -> String {
        var result = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if result.lowercased().hasSuffix("." + pathExtension.lowercased()) {
            result = String(result.dropLast(pathExtension.count + 1))
        }
        result = result.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        while result.hasPrefix(".") { result.removeFirst() }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 画像・動画の名前を変える。注釈・収録情報・文字起こしなど、対になるファイルもいっしょに変える。
    /// 撮った日時（作成日）は変わらないので、一覧の並びもそのまま。
    /// - Returns: 新しい場所。
    @discardableResult
    func rename(_ item: HistoryItem, to newName: String) throws -> URL {
        let pathExtension = item.url.pathExtension
        let name = Self.sanitizedName(newName, extension: pathExtension)
        guard !name.isEmpty else { throw RenameError.emptyName }
        let destination = item.url.deletingLastPathComponent().appendingPathComponent(name).appendingPathExtension(pathExtension)
        guard destination.lastPathComponent != item.url.lastPathComponent else { return item.url }

        // 開いているウィンドウは元の場所に書き戻すので、開いている間は変えない。
        let key = item.url.standardizedFileURL
        if NSApp.windows.contains(where: { $0.isVisible && $0.representedURL?.standardizedFileURL == key })
            || TranscriptWindowController.isOpen(for: key)
            || TranscriptionCoordinator.shared.job(for: key) != nil
            || TranscriptionCoordinator.shared.isSummarizing(key) {
            throw RenameError.inUse
        }

        // 大文字・小文字だけの違いは同じファイルとみなされるので、そのときは「すでにある」にしない。
        let sameFileDifferentCase = destination.lastPathComponent.lowercased() == item.url.lastPathComponent.lowercased()
        let pairs = [(item.url, destination)] + sidecarURLs(for: item).map { sidecar in
            let suffix = String(sidecar.lastPathComponent.dropFirst(item.url.deletingPathExtension().lastPathComponent.count))
            return (sidecar, destination.deletingLastPathComponent().appendingPathComponent(name + suffix))
        }
        if !sameFileDifferentCase {
            for (_, target) in pairs where fileManager.fileExists(atPath: target.path) {
                throw RenameError.alreadyExists(target.lastPathComponent)
            }
        }

        try fileManager.moveItem(at: item.url, to: destination)
        for (source, target) in pairs.dropFirst() where fileManager.fileExists(atPath: source.path) {
            try? fileManager.moveItem(at: source, to: target)
        }
        thumbnailCache[item.id] = nil
        VoiceprintStore.shared.videoDidMove(from: item.url, to: destination)
        reload()
        return destination
    }

    /// 画像・動画と対になって置かれるファイル（注釈・収録情報・ポスター・文字起こし・書き出し先の記録）。移動・名前の変更・削除でいっしょに扱う。
    private func sidecarURLs(for item: HistoryItem) -> [URL] {
        var urls = [annotationsURL(for: item.url), exportsURL(for: item.url)]
        if item.kind == .video {
            urls.append(recordingInfoURL(for: item.url))
            urls.append(posterURL(for: item.url))
            urls.append(editedPosterURL(for: item.url))
            urls.append(transcriptURL(for: item.url))
        }
        return urls
    }

    private static func unique(_ urls: [URL]) -> [URL] {
        var seen = Set<String>()
        return urls.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }

    /// 動画ファイルを開いて長さ・大きさ・最初のコマを調べる。
    private static func inspectRecording(at url: URL) async -> (RecordingInfo?, CGImage?) {
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration),
              let track = try? await asset.loadTracks(withMediaType: .video).first,
              let size = try? await track.load(.naturalSize)
        else { return (nil, nil) }

        let audioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        let info = RecordingInfo(
            duration: duration.seconds,
            pixelWidth: Int(size.width),
            pixelHeight: Int(size.height),
            hasSystemAudio: !audioTracks.isEmpty,
            hasMicrophone: audioTracks.count > 1
        )

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        let poster = try? await generator.image(at: .zero).image
        return (info, poster)
    }

    private func recordingInfoURL(for videoURL: URL) -> URL {
        videoURL.deletingPathExtension().appendingPathExtension("recording.json")
    }

    /// 注釈を付けた動画の、注釈込みの見本のコマ。あれば一覧のサムネイルに使う。
    private func editedPosterURL(for videoURL: URL) -> URL {
        videoURL.deletingPathExtension().appendingPathExtension("edited.jpg")
    }

    /// 注釈込みの見本のコマを保存する。nil なら消す（注釈をすべて消したとき）。
    func saveEditedPoster(_ image: CGImage?, for videoURL: URL) {
        let url = editedPosterURL(for: videoURL)
        if let image, fileManager.fileExists(atPath: videoURL.path), let data = ImageExporter.data(from: image, format: .jpeg, jpegQuality: 0.8) {
            try? data.write(to: url, options: .atomic)
        } else {
            try? fileManager.removeItem(at: url)
        }
        thumbnailCache[videoURL.lastPathComponent] = nil
        thumbnailRevision &+= 1
    }

    private func posterURL(for videoURL: URL) -> URL {
        videoURL.deletingPathExtension().appendingPathExtension("poster.jpg")
    }

    private func loadRecordingInfo(for videoURL: URL) -> RecordingInfo? {
        guard let data = try? Data(contentsOf: recordingInfoURL(for: videoURL)) else { return nil }
        return try? JSONDecoder().decode(RecordingInfo.self, from: data)
    }

    // MARK: - 注釈（オブジェクトのまま保存）

    /// 画像と対になる注釈のサイドカー。`Kiroku-....png` に対して `Kiroku-....json`。
    private func annotationsURL(for imageURL: URL) -> URL {
        imageURL.deletingPathExtension().appendingPathExtension("json")
    }

    /// 編集内容をオブジェクトのまま書き出す。ラスターへ焼き込まないので、
    /// 次に開いたときも引き続き動かしたり編集し直したりできる。
    @discardableResult
    func saveDocument(_ document: AnnotationDocument, for imageURL: URL) -> Bool {
        // エディタを開いたまま履歴から消した画像には書き戻さない（注釈のファイルだけが残り続けてしまう）。
        guard fileManager.fileExists(atPath: imageURL.path) else { return false }
        do {
            let data = try JSONEncoder().encode(document)
            try data.write(to: annotationsURL(for: imageURL), options: .atomic)
            thumbnailCache[imageURL.lastPathComponent] = nil
            // 履歴ウィンドウを開いたまま編集しても、サムネイルが注釈込みの見た目に追従するようにする。
            thumbnailRevision &+= 1
            return true
        } catch {
            return false
        }
    }

    func loadDocument(for item: HistoryItem) -> AnnotationDocument? {
        guard let data = try? Data(contentsOf: annotationsURL(for: item.url)) else { return nil }
        return try? JSONDecoder().decode(AnnotationDocument.self, from: data)
    }

    /// 動画の編集内容（注釈と表示時間・トリム）を書き出す。
    @discardableResult
    func saveVideoDocument(_ document: VideoDocument, for videoURL: URL) -> Bool {
        guard fileManager.fileExists(atPath: videoURL.path) else { return false }
        do {
            let data = try JSONEncoder().encode(document)
            try data.write(to: annotationsURL(for: videoURL), options: .atomic)
            return true
        } catch {
            return false
        }
    }

    func loadVideoDocument(for videoURL: URL) -> VideoDocument? {
        guard let data = try? Data(contentsOf: annotationsURL(for: videoURL)) else { return nil }
        return try? JSONDecoder().decode(VideoDocument.self, from: data)
    }

    // MARK: - 書き出したファイル

    /// 履歴のファイルから書き出したもの 1 件。書き出したあとに中身が変わっていないかを、更新日時で見分ける。
    private struct ExportRecord: Codable {
        var path: String
        var modified: Date?
    }

    /// 直前の削除でゴミ箱へ移した書き出しファイル（ゴミ箱の中の場所）。検証の後片付けに使う。
    private(set) var lastTrashedExports: [URL] = []

    /// 書き出したファイルの一覧のサイドカー。`Kiroku-....png` に対して `Kiroku-....exports.json`。
    private func exportsURL(for url: URL) -> URL {
        url.deletingPathExtension().appendingPathExtension("exports.json")
    }

    private func loadExportRecords(for url: URL) -> [ExportRecord] {
        guard let data = try? Data(contentsOf: exportsURL(for: url)) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([ExportRecord].self, from: data)) ?? []
    }

    /// 履歴のファイルから書き出したことを覚えておく。履歴から削除するときに、いっしょにゴミ箱へ移す。
    /// 履歴の外のファイル（履歴を保存しない設定で開いた動画など）から書き出したときは何もしない。
    func recordExport(_ exportURL: URL, from sourceURL: URL) {
        let source = sourceURL.standardizedFileURL
        let export = exportURL.standardizedFileURL
        // 書き出し先が履歴の保存先なら、それ自体が別の履歴として一覧に出るので結び付けない。
        guard source != export,
              fileManager.fileExists(atPath: source.path),
              isInHistory(source),
              !isInHistory(export)
        else { return }

        let modified = (try? export.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        var records = loadExportRecords(for: source).filter { $0.path != export.path }
        records.append(ExportRecord(path: export.path, modified: modified))

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(records) {
            try? data.write(to: exportsURL(for: source), options: .atomic)
        }
    }

    /// 履歴の保存先に直接置かれた画像・動画か。
    private func isInHistory(_ url: URL) -> Bool {
        let parent = url.deletingLastPathComponent().standardizedFileURL.path
        switch url.pathExtension.lowercased() {
        case "png":                                              return parent == imageDirectory.standardizedFileURL.path
        case let ext where Self.videoExtensions.contains(ext):  return parent == videoDirectory.standardizedFileURL.path
        default:                                                 return false
        }
    }

    /// 書き出したファイルをゴミ箱へ移す。書き出したあとに上書きされたり手を加えられたりしたもの
    /// （更新日時が変わったもの）は、別のファイルになっているかもしれないので残す。
    /// - Returns: ゴミ箱へ移した件数。
    @discardableResult
    private func trashExports(of item: HistoryItem) -> Int {
        var trashed = 0
        lastTrashedExports = []
        for record in loadExportRecords(for: item.url) {
            let url = URL(fileURLWithPath: record.path)
            guard url.standardizedFileURL != item.url.standardizedFileURL,
                  let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]),
                  values.isRegularFile == true
            else { continue }
            if let recorded = record.modified, let current = values.contentModificationDate,
               abs(current.timeIntervalSince(recorded)) > 1 {
                continue
            }
            var resulting: NSURL?
            if (try? fileManager.trashItem(at: url, resultingItemURL: &resulting)) != nil {
                trashed += 1
                if let resulting { lastTrashedExports.append(resulting as URL) }
            }
        }
        return trashed
    }

    /// 書き出したファイルのうち、今も残っているもの（削除の確認に件数を出すのに使う）。
    func existingExportCount(of items: [HistoryItem]) -> Int {
        items.reduce(0) { total, item in
            total + loadExportRecords(for: item.url).filter { fileManager.fileExists(atPath: $0.path) }.count
        }
    }

    // MARK: - 文字起こし

    /// 動画と対になる文字起こし。`Kiroku-....mov` に対して `Kiroku-....transcript.json`。
    func transcriptURL(for videoURL: URL) -> URL {
        videoURL.deletingPathExtension().appendingPathExtension("transcript.json")
    }

    func loadTranscript(for videoURL: URL) -> Transcript? {
        guard let data = try? Data(contentsOf: transcriptURL(for: videoURL)) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(Transcript.self, from: data)
    }

    @discardableResult
    func saveTranscript(_ transcript: Transcript, for videoURL: URL) -> Bool {
        guard fileManager.fileExists(atPath: videoURL.path) else { return false }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(transcript),
              (try? data.write(to: transcriptURL(for: videoURL), options: .atomic)) != nil
        else { return false }
        transcriptTextCache[videoURL.standardizedFileURL.path] = Self.searchableText(of: transcript)
        // 履歴の一覧の印を付ける。
        let key = videoURL.standardizedFileURL
        if let index = items.firstIndex(where: { $0.url.standardizedFileURL == key }), !items[index].hasTranscript {
            items[index].hasTranscript = true
        }
        return true
    }

    // MARK: - 検索

    /// 検索の語に合うか。空白で区切った語がすべて、名前・日付・文字起こしの本文のどこかに入っていれば合う。
    /// 大文字・小文字、全角・半角の違いは無視する。
    func matches(_ item: HistoryItem, query: HistorySearchQuery) -> Bool {
        guard !query.isEmpty else { return true }
        let metadata = Self.searchableMetadata(of: item)
        let transcript = transcriptText(for: item)
        return query.terms.allSatisfy { term in
            HistorySearchQuery.contains(metadata, term) || transcript.map { HistorySearchQuery.contains($0, term) } == true
        }
    }

    /// 名前や日付では合わず、文字起こしの本文で合った語があれば、その語を含む発言（一覧に添えて見せる）。
    func transcriptSnippet(for item: HistoryItem, query: HistorySearchQuery) -> String? {
        guard !query.isEmpty, item.hasTranscript else { return nil }
        let metadata = Self.searchableMetadata(of: item)
        guard let term = query.terms.first(where: { !HistorySearchQuery.contains(metadata, $0) }),
              let text = transcriptText(for: item)
        else { return nil }
        // 1 行目は話者の名前の一覧なので、発言の行を優先する。
        let lines = text.split(separator: "\n").map(String.init)
        return lines.dropFirst().first { HistorySearchQuery.contains($0, term) }
            ?? lines.first { HistorySearchQuery.contains($0, term) }.map { "話者: \($0)" }
    }

    /// 文字起こしの本文（話者の名前と発言を 1 行ずつ）。文字起こしの無い動画・画像は nil。
    private func transcriptText(for item: HistoryItem) -> String? {
        guard item.kind == .video, item.hasTranscript else { return nil }
        let key = item.url.standardizedFileURL.path
        if let cached = transcriptTextCache[key] { return cached }
        guard let transcript = loadTranscript(for: item.url) else { return nil }
        let text = Self.searchableText(of: transcript)
        transcriptTextCache[key] = text
        return text
    }

    private static func searchableText(of transcript: Transcript) -> String {
        let names = transcript.speakers.map(\.name).joined(separator: " ")
        // 英語の発言は、日本語訳でも見つかるようにする。
        let lines = transcript.groupedTurns().map { turn in
            "\(transcript.speakerName(for: turn.speakerKey))：\(turn.text)" + (turn.translation.map { "（\($0)）" } ?? "")
        }
        return ([names] + lines).joined(separator: "\n")
    }

    /// 名前・ファイル名と、日付のいろいろな書き方（「12月15日」「2025/12/15」「12/15」「2025-12-15」）。
    private static func searchableMetadata(of item: HistoryItem) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let dates = ["yyyy/MM/dd", "yyyy/M/d", "M/d", "MM/dd", "yyyy-MM-dd", "yyyy年M月d日"].map { format -> String in
            formatter.dateFormat = format
            return formatter.string(from: item.date)
        }
        return ([item.displayName, item.url.lastPathComponent, item.dateText] + dates).joined(separator: "\n")
    }

    /// 文字起こし済みの動画（新しい順）。メニューバーの「文字起こし」に並べる。
    var transcribedVideos: [HistoryItem] {
        items.filter { $0.kind == .video && $0.hasTranscript }
    }

    /// 履歴にある動画なら、その収録情報。
    func recordingInfo(for videoURL: URL) -> RecordingInfo? {
        loadRecordingInfo(for: videoURL)
    }

    /// 会議の収録の置き場所。`251215103000 週次定例.mov` のように、始めた日時（年は下 2 桁）と会議名にする。
    /// 同じ名前のものがあれば `251215103000 週次定例 (2).mov` のように番号を付ける。
    /// 会議名がファイル名に使えない文字だけのときは nil（いつもの名前にする）。
    private func meetingRecordingURL(in folder: URL, date: Date, title: String) -> URL? {
        // 長すぎる名前はファイルシステムが受け付けないので、ほどほどで切る。
        let name = String(Self.sanitizedName(title, extension: "mov").prefix(80))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyMMddHHmmss"
        let base = "\(formatter.string(from: date)) \(name)"

        var candidate = folder.appendingPathComponent(base).appendingPathExtension("mov")
        var number = 2
        while fileManager.fileExists(atPath: candidate.path) {
            candidate = folder.appendingPathComponent("\(base) (\(number))").appendingPathExtension("mov")
            number += 1
        }
        return candidate
    }

    /// 同じ秒に複数撮ってもぶつからないよう、ミリ秒まで入れる。
    private func fileName(for date: Date, extension pathExtension: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return "Kiroku-\(formatter.string(from: date)).\(pathExtension)"
    }

    // MARK: - 読み込み

    func reload() {
        let keys: [URLResourceKey] = [.creationDateKey, .contentModificationDateKey, .fileSizeKey]
        let imageFolder = imageDirectory.standardizedFileURL.path
        let videoFolder = videoDirectory.standardizedFileURL.path

        // 画像は画像の保存先から、動画は動画の保存先から拾う（同じフォルダでも構わない）。
        let urls = Self.unique([imageDirectory, videoDirectory]).flatMap { folder in
            ((try? fileManager.contentsOfDirectory(
                at: folder,
                includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles]
            )) ?? []).filter { url in
                let parent = url.deletingLastPathComponent().standardizedFileURL.path
                switch url.pathExtension.lowercased() {
                case "png":                        return parent == imageFolder
                case let ext where Self.videoExtensions.contains(ext): return parent == videoFolder
                default:                           return false
                }
            }
        }

        items = urls
            .compactMap { url -> HistoryItem? in
                let values = try? url.resourceValues(forKeys: Set(keys))
                let date = values?.creationDate ?? values?.contentModificationDate ?? .distantPast
                let fileSize = values?.fileSize.map(Int64.init)

                switch url.pathExtension.lowercased() {
                case "png":
                    return HistoryItem(url: url, date: date, pixelSize: Self.pixelSize(of: url), fileSize: fileSize)
                case let ext where Self.videoExtensions.contains(ext):
                    let info = loadRecordingInfo(for: url)
                    return HistoryItem(
                        url: url,
                        date: date,
                        pixelSize: info.map { CGSize(width: $0.pixelWidth, height: $0.pixelHeight) },
                        kind: .video,
                        duration: info?.duration,
                        fileSize: fileSize,
                        hasTranscript: fileManager.fileExists(atPath: transcriptURL(for: url).path)
                    )
                default:
                    return nil
                }
            }
            .sorted { $0.date > $1.date }
    }

    private static func pixelSize(of url: URL) -> CGSize? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        return CGSize(width: width, height: height)
    }

    // MARK: - 削除

    /// 保持期間を過ぎたファイルを実際に削除する。期間は画像と動画で別々に判定する。
    /// - Returns: 削除した件数。
    @discardableResult
    func purgeExpired(now: Date = Date()) -> Int {
        reload()
        var removed = 0
        // 期限切れの自動削除では、書き出したファイル（利用者が残すつもりで書き出したもの）には触れない。
        for item in items where Self.isExpired(item, now: now) {
            if delete(item, includingExports: false, reloading: false) { removed += 1 }
        }
        if removed > 0 { reload() }
        return removed
    }

    private static func isExpired(_ item: HistoryItem, now: Date) -> Bool {
        let retention = item.kind.retention
        // 「保存しない」に切り替えたときは、残っているものもすべて消す。
        guard retention.keepsHistory else { return true }
        guard let expiration = retention.expirationDate(from: now) else { return false }
        return item.date < expiration
    }

    /// 履歴から削除する。本体と対になるファイルはディスクから消す。
    /// - Parameter includingExports: true なら、この画像・動画から書き出したファイルもゴミ箱へ移す。
    @discardableResult
    func delete(_ item: HistoryItem, includingExports: Bool = true, reloading: Bool = true) -> Bool {
        do {
            try fileManager.removeItem(at: item.url)
            if includingExports { trashExports(of: item) }
            // 文字起こし・サマリーの途中なら止める（消した動画のために裏で動き続けないように）。
            if item.kind == .video {
                TranscriptionCoordinator.shared.cancel(item.url)
                TranscriptionCoordinator.shared.cancelSummary(item.url)
            }
            transcriptTextCache[item.url.standardizedFileURL.path] = nil
            for sidecar in sidecarURLs(for: item) {
                try? fileManager.removeItem(at: sidecar)
            }
            thumbnailCache[item.id] = nil
            if reloading { reload() }
            return true
        } catch {
            return false
        }
    }

    /// - Parameter kind: 指定すれば、その種類（画像だけ・動画だけ）を消す。
    @discardableResult
    func removeAll(kind: HistoryItemKind? = nil) -> Int {
        reload()
        var removed = 0
        for item in items where kind == nil || item.kind == kind {
            if delete(item, reloading: false) { removed += 1 }
        }
        reload()
        return removed
    }

    // MARK: - 読み出し

    func image(for item: HistoryItem) -> CGImage? {
        guard item.kind == .image, let source = CGImageSourceCreateWithURL(item.url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    /// 一覧用の縮小画像。編集済みなら注釈も乗せた見た目にする。
    func thumbnail(for item: HistoryItem, maxPixelSize: Int = 480) -> NSImage? {
        if let cached = thumbnailCache[item.id] { return cached }

        if item.kind == .image, let document = loadDocument(for: item), !document.annotations.isEmpty {
            if let flattened = flattenedImage(for: item, document: document),
               let scaled = Self.resizedThumbnail(of: flattened, maxPixelSize: maxPixelSize) {
                thumbnailCache[item.id] = scaled
                return scaled
            }
        }

        let sourceURL: URL
        if item.kind == .video {
            let edited = editedPosterURL(for: item.url)
            sourceURL = fileManager.fileExists(atPath: edited.path) ? edited : posterURL(for: item.url)
        } else {
            sourceURL = item.url
        }
        guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }

        let image = NSImage(
            cgImage: cgImage,
            size: NSSize(width: cgImage.width / 2, height: cgImage.height / 2)
        )
        thumbnailCache[item.id] = image
        return image
    }

    /// 元画像の上に注釈を焼き込んだもの（表示専用。ファイルには書き出さない）。
    private func flattenedImage(for item: HistoryItem, document: AnnotationDocument) -> CGImage? {
        guard let base = image(for: item) else { return nil }
        let store = AnnotationStore(
            image: base,
            pointSize: CGSize(width: base.width, height: base.height),
            document: document
        )
        return AnnotationRenderer.flatten(store)
    }

    /// CGContext で描き直して縮小する。ImageIO のサムネイル API は元がファイルにある前提のため、
    /// メモリ上でしか存在しないフラット化済み画像にはこちらを使う。
    private static func resizedThumbnail(of image: CGImage, maxPixelSize: Int) -> NSImage? {
        let longestSide = CGFloat(max(image.width, image.height))
        let scale = min(1, CGFloat(maxPixelSize) / longestSide)
        let width = max(1, Int((CGFloat(image.width) * scale).rounded()))
        let height = max(1, Int((CGFloat(image.height) * scale).rounded()))

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else { return nil }

        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let resized = context.makeImage() else { return nil }

        return NSImage(cgImage: resized, size: NSSize(width: width / 2, height: height / 2))
    }

    func revealInFinder(_ item: HistoryItem) {
        NSWorkspace.shared.activateFileViewerSelecting([item.url])
    }
}

/// 履歴の検索の語。空白（全角も）で区切り、すべての語に合うものを探す。
struct HistorySearchQuery: Equatable {
    let terms: [String]

    init(_ text: String) {
        terms = text
            .components(separatedBy: CharacterSet.whitespacesAndNewlines)
            .filter { !$0.isEmpty }
    }

    var isEmpty: Bool { terms.isEmpty }

    static func contains(_ text: String, _ term: String) -> Bool {
        text.range(of: term, options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive]) != nil
    }
}
