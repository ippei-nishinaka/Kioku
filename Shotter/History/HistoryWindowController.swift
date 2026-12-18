import AppKit
import SwiftUI

/// 履歴の絞り込み。開いたときは常に「すべて」（画像と動画の両方）。
enum HistoryFilter: String, CaseIterable, Identifiable {
    case all
    case images
    case videos

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all:    return "すべて"
        case .images: return "画像"
        case .videos: return "動画"
        }
    }

    var kind: HistoryItemKind? {
        switch self {
        case .all:    return nil
        case .images: return .image
        case .videos: return .video
        }
    }

    func includes(_ item: HistoryItem) -> Bool {
        kind == nil || item.kind == kind
    }
}

struct HistoryView: View {

    @ObservedObject var store: HistoryStore

    /// 「すべて削除」の確認。
    @State private var isConfirmingRemoveAll = false

    @State private var filter: HistoryFilter = .all

    /// 検索欄の文字。名前・日付・文字起こしの本文で絞り込む。
    @State private var searchText = ""
    @FocusState private var isSearchFocused: Bool

    init(store: HistoryStore) {
        self.store = store
        #if DEBUG
        // --debug-history-filter <all|images|videos> で、絞り込んだ状態で開く（見た目の確認用）。
        if let index = CommandLine.arguments.firstIndex(of: "--debug-history-filter"),
           CommandLine.arguments.indices.contains(index + 1),
           let initial = HistoryFilter(rawValue: CommandLine.arguments[index + 1]) {
            _filter = State(initialValue: initial)
        }
        // --debug-history-search <語> で、検索した状態で開く（見た目の確認用）。
        if let index = CommandLine.arguments.firstIndex(of: "--debug-history-search"),
           CommandLine.arguments.indices.contains(index + 1) {
            _searchText = State(initialValue: CommandLine.arguments[index + 1])
        }
        #endif
    }

    private let columns = [GridItem(.adaptive(minimum: 190, maximum: 260), spacing: 14)]

    private var query: HistorySearchQuery { HistorySearchQuery(searchText) }

    private var shownItems: [HistoryItem] {
        // サムネイルが描き直されたら一覧も描き直す。
        _ = store.thumbnailRevision
        let query = query
        return store.items.filter { filter.includes($0) && store.matches($0, query: query) }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()

            if shownItems.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 14) {
                        ForEach(shownItems) { item in
                            HistoryCell(store: store, item: item, snippet: store.transcriptSnippet(for: item, query: query))
                        }
                    }
                    .padding(14)
                }
            }
        }
        .frame(minWidth: 640, minHeight: 420)
        .onAppear { store.reload() }
    }

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text("履歴")
                    .font(.headline)
                Text(retentionDescription)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .help(retentionDescription)
            }

            Spacer()

            searchField

            Picker("表示", selection: $filter) {
                ForEach(HistoryFilter.allCases) { filter in
                    Text("\(filter.title)（\(count(of: filter))）").tag(filter)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .help("画像だけ・動画だけに絞り込めます")

            Button { isConfirmingRemoveAll = true } label: {
                // 検索中は、見えていないものまで消さないよう使えなくする。
                // 絞り込みでボタンの文字が変わっても幅が変わらないよう、いちばん長い文言の幅を確保しておく。
                // （幅が変わると、左隣の絞り込みのボタンまで動いてしまう）
                ZStack {
                    ForEach(HistoryFilter.allCases) { filter in
                        Text(Self.removeTitle(for: filter)).hidden()
                    }
                    Text(removeTitle)
                }
            }
                .disabled(shownItems.isEmpty || !query.isEmpty)
                .help(query.isEmpty ? "" : "検索している間は使えません")
                .confirmationDialog(
                    "\(removeTarget)をすべて削除しますか？",
                    isPresented: $isConfirmingRemoveAll,
                    titleVisibility: .visible
                ) {
                    Button(removeTitle, role: .destructive) { store.removeAll(kind: filter.kind) }
                    Button("キャンセル", role: .cancel) {}
                } message: {
                    Text(removeAllMessage)
                }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private var searchField: some View {
        HStack(spacing: 4) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("名前・日付・文字起こし", text: $searchText)
                .textFieldStyle(.plain)
                .focused($isSearchFocused)
                .onExitCommand { searchText = "" }
            if !searchText.isEmpty {
                Button { searchText = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("検索をやめる")
            }
        }
        .font(.system(size: 12))
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .frame(width: 180)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(0.06)))
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(isSearchFocused ? Color.accentColor.opacity(0.7) : Color.primary.opacity(0.1))
        )
        .help("名前・撮った日付（12/15 や 12月15日）・文字起こしの中身で探せます。空白で区切ると、すべてを含むものを探します")
        .background(
            // ⌘F で検索欄へ。
            Button("") { isSearchFocused = true }
                .keyboardShortcut("f", modifiers: .command)
                .hidden()
        )
    }

    private func count(of filter: HistoryFilter) -> Int {
        let query = query
        return store.items.filter { filter.includes($0) && store.matches($0, query: query) }.count
    }

    /// 削除ボタンは、絞り込んでいるときはその種類だけを対象にする。
    private var removeTarget: String {
        switch filter {
        case .all:    return "履歴"
        case .images: return "画像の履歴"
        case .videos: return "動画の履歴"
        }
    }

    private var removeTitle: String {
        Self.removeTitle(for: filter)
    }

    private var removeAllMessage: String {
        let message = "\(shownItems.count) 件のファイルがディスクから削除されます。元に戻せません。"
        let exports = store.existingExportCount(of: shownItems)
        return exports > 0 ? message + "\nここから書き出したファイル \(exports) 件はゴミ箱へ移します。" : message
    }

    private static func removeTitle(for filter: HistoryFilter) -> String {
        filter == .all ? "すべて削除" : "\(filter.title)をすべて削除"
    }

    private var retentionDescription: String {
        let total = ByteCountFormatter.string(fromByteCount: store.totalFileSize, countStyle: .file)
        let image = Self.retentionPhrase(Preferences.historyRetention)
        let video = Self.retentionPhrase(Preferences.videoHistoryRetention)
        return "\(store.items.count) 件（\(total)）・画像は\(image)、動画は\(video)"
    }

    private var emptyTitle: String {
        switch filter {
        case .all:    return "履歴はまだありません"
        case .images: return "画像の履歴はありません"
        case .videos: return "動画の履歴はありません"
        }
    }

    private static func retentionPhrase(_ retention: HistoryRetention) -> String {
        switch retention {
        case .disabled: return "保存しない設定"
        case .forever:  return "自動削除しない設定"
        default:        return "\(retention.title)で自動削除"
        }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: query.isEmpty ? "clock.arrow.circlepath" : "magnifyingglass")
                .font(.system(size: 34))
                .foregroundStyle(.tertiary)
            Text(query.isEmpty ? emptyTitle : "「\(searchText.trimmingCharacters(in: .whitespaces))」に合うものはありません")
                .foregroundStyle(.secondary)
            Text(query.isEmpty
                 ? "撮影した画像や収録した動画がここに残ります。"
                 : "名前・撮った日付・文字起こしの中身で探しています。")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct HistoryCell: View {

    @ObservedObject var store: HistoryStore
    @ObservedObject private var transcription = TranscriptionCoordinator.shared
    let item: HistoryItem
    /// 文字起こしの中身で検索に合ったとき、その発言。
    var snippet: String?

    @State private var isHovering = false
    @State private var isRenaming = false
    @State private var draftName = ""
    @FocusState private var isNameFocused: Bool
    /// 削除の確認（書き出したファイルがあるときだけ出す）に表示する件数。
    @State private var exportCountToConfirm = 0
    @State private var isConfirmingDelete = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            thumbnail
                .contentShape(Rectangle())
                .onTapGesture { open() }
            if isRenaming {
                TextField("名前", text: $draftName)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11))
                    .focused($isNameFocused)
                    .onSubmit(commitRename)
                    .onExitCommand { isRenaming = false }
                    .onChange(of: isNameFocused) { focused in
                        if !focused && isRenaming { commitRename() }
                    }
            } else {
                Text(item.displayName)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(item.url.lastPathComponent + "（ダブルクリックで名前を変更）")
                    .onTapGesture(count: 2) { startRenaming() }
            }
            Text(subtitle)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            if let snippet {
                Label(snippet, systemImage: "text.bubble")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .help(snippet)
                    .onTapGesture { TranscriptWindowController.show(for: item.url) }
            }
        }
        .onHover { isHovering = $0 }
        .contextMenu {
            if item.kind == .video {
                Button("動画エディタで開く") { open() }
                Button("QuickTime Player で再生") { NSWorkspace.shared.open(item.url) }
                Divider()
                if item.hasTranscript {
                    Button("文字起こしを開く") { TranscriptWindowController.show(for: item.url) }
                } else if transcription.job(for: item.url) != nil {
                    Button("文字起こしの進み具合を見る") { TranscriptWindowController.show(for: item.url) }
                } else {
                    Button("文字起こしする") { TranscriptWindowController.show(for: item.url, startsIfNeeded: true) }
                }
            } else {
                Button("注釈エディタで開く") { open() }
            }
            Button("コピー") { copyToPasteboard() }
            Button("名前を変更…") { startRenaming() }
            Button("Finder で表示") { store.revealInFinder(item) }
            Divider()
            Button("削除", role: .destructive) { requestDelete() }
        }
        .confirmationDialog(
            "「\(item.displayName)」を削除しますか？",
            isPresented: $isConfirmingDelete,
            titleVisibility: .visible
        ) {
            Button("削除", role: .destructive) { store.delete(item) }
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text("このファイルから書き出したファイル \(exportCountToConfirm) 件もゴミ箱へ移します。")
        }
        .help(item.kind == .video ? "クリックで動画エディタを開きます" : "クリックで注釈エディタを開きます")
    }

    /// 書き出したファイルがあれば、それもゴミ箱へ移すことを確かめてから消す。無ければこれまでどおりすぐ消す。
    private func requestDelete() {
        let count = store.existingExportCount(of: [item])
        if count > 0 {
            exportCountToConfirm = count
            isConfirmingDelete = true
        } else {
            store.delete(item)
        }
    }

    @ViewBuilder
    private var thumbnail: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.06))

            if let image = store.thumbnail(for: item) {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .padding(4)
            }

            if item.kind == .video {
                Image(systemName: "play.circle.fill")
                    .font(.system(size: 30))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(Color.white, Color.black.opacity(0.5))
            }
        }
        .frame(height: 120)
        .overlay(alignment: .bottomTrailing) {
            if let duration = item.duration {
                VideoDurationBadge(duration: duration)
                    .padding(8)
            }
        }
        .overlay(alignment: .topLeading) {
            transcriptBadge.padding(8)
        }
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(
                    isHovering ? Color.accentColor : Color.primary.opacity(0.12),
                    lineWidth: isHovering ? 2 : 1
                )
        )
    }

    /// 文字起こし済み・文字起こし中の印。クリックで文字起こしのウィンドウを開く。
    @ViewBuilder
    private var transcriptBadge: some View {
        if item.kind == .video {
            if let job = transcription.job(for: item.url) {
                badge(
                    job.progress.map { "文字起こし中 \(Int($0 * 100))%" } ?? "文字起こし待ち",
                    systemImage: "waveform"
                )
            } else if item.hasTranscript {
                badge("文字起こし", systemImage: "text.bubble.fill")
            }
        }
    }

    private func badge(_ title: String, systemImage: String) -> some View {
        Button {
            TranscriptWindowController.show(for: item.url)
        } label: {
            Label(title, systemImage: systemImage)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.accentColor.opacity(0.9)))
        }
        .buttonStyle(.plain)
        .help("クリックで文字起こしを開きます")
    }

    private func open() {
        guard item.kind == .image else {
            VideoEditorWindowController.present(url: item.url)
            return
        }
        guard let image = store.image(for: item) else { return }
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        EditorWindowController.present(
            image: image,
            pointSize: CGSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale),
            historyURL: item.url,
            document: store.loadDocument(for: item)
        )
    }

    /// 名前を変えたものは、撮った日時も添える。
    private var subtitle: String {
        [item.customName != nil ? item.dateText : nil, item.sizeDescription.isEmpty ? nil : item.sizeDescription]
            .compactMap { $0 }
            .joined(separator: "・")
    }

    private func startRenaming() {
        draftName = item.baseName
        isRenaming = true
        DispatchQueue.main.async { isNameFocused = true }
    }

    private func commitRename() {
        guard isRenaming else { return }
        isRenaming = false
        let name = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != item.baseName else { return }
        do {
            try store.rename(item, to: name)
        } catch {
            AlertPresenter.showError(error, title: "名前を変えられませんでした")
        }
    }

    private func copyToPasteboard() {
        if item.kind == .video {
            Pasteboard.copy(fileURL: item.url)
        } else {
            guard let image = store.image(for: item) else { return }
            Pasteboard.copy(image)
        }
        HUDPresenter.show("クリップボードにコピーしました", symbolName: "checkmark.circle.fill")
    }
}

@MainActor
final class HistoryWindowController: NSWindowController, NSWindowDelegate {

    private static var shared: HistoryWindowController?

    static func show() {
        HistoryStore.shared.reload()

        if let existing = shared {
            NSApp.activate(ignoringOtherApps: true)
            existing.window?.makeKeyAndOrderFront(nil)
            return
        }

        let controller = HistoryWindowController()
        shared = controller

        NSApp.activate(ignoringOtherApps: true)
        controller.showWindow(nil)
        controller.window?.center()
        controller.window?.makeKeyAndOrderFront(nil)
    }

    private init() {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 760, height: 520),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Shotter の履歴"
        window.isReleasedWhenClosed = false

        super.init(window: window)
        window.delegate = self
        window.contentView = NSHostingView(rootView: HistoryView(store: HistoryStore.shared))
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func windowWillClose(_ notification: Notification) {
        Self.shared = nil
    }
}
