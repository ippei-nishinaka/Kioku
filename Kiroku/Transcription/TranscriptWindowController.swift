import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers
#if canImport(Translation) && compiler(>=6.2)
import Translation
#endif

/// 文字起こしのウィンドウの中身。
@MainActor
final class TranscriptViewModel: ObservableObject {

    typealias Turn = Transcript.Turn

    let videoURL: URL
    @Published private(set) var transcript: Transcript? {
        didSet { refreshTurns() }
    }
    /// 発言（同じ人の続けての区切りをまとめたもの）。`transcript` が変わるたびに 1 回だけ作る。
    private(set) var turns: [Turn] = []
    /// 収録中のライブ文字起こしを映すときだけ入る。動画の文字起こしではないので、保存や声紋の登録はしない。
    let live: LiveTranscriber?
    private var liveObservation: AnyCancellable?

    var isLive: Bool { live != nil }

    /// 収録中の文字起こしを映す。
    init(live: LiveTranscriber) {
        self.live = live
        videoURL = URL(fileURLWithPath: "/Kiroku-live-transcript")
        transcript = live.transcript
        refreshTurns() // init の中では didSet が呼ばれない
        liveObservation = live.$transcript.sink { [weak self] in self?.transcript = $0 }
    }

    init(videoURL: URL) {
        self.live = nil
        self.videoURL = videoURL
        reload()
        #if DEBUG
        // --debug-transcript-search <語> / --debug-transcript-speaker <話者のキー> で、絞り込んだ状態で開く（見た目の確認用）。
        let arguments = CommandLine.arguments
        if let index = arguments.firstIndex(of: "--debug-transcript-search"), arguments.indices.contains(index + 1) {
            searchText = arguments[index + 1]
        }
        if let index = arguments.firstIndex(of: "--debug-transcript-speaker"), arguments.indices.contains(index + 1) {
            speakerFilter = [arguments[index + 1]]
        }
        #endif
    }

    func reload() {
        if let live { transcript = live.transcript; return }
        transcript = HistoryStore.shared.loadTranscript(for: videoURL)
    }

    private func refreshTurns() {
        // 収録中は、一文ごとに行を分けて出す（まとめると、段落が伸びるだけで遅く見える）。
        turns = transcript?.groupedTurns(mergingGap: isLive ? nil : 2.0) ?? []
    }

    // MARK: 検索・絞り込み

    /// 検索欄の文字。空白（全角も）で区切った語をすべて含む発言だけを出す。
    @Published var searchText = ""
    /// 出す話者。空ならすべての話者。
    @Published var speakerFilter: Set<String> = []

    var searchTerms: [String] {
        searchText.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
    }

    var isFiltering: Bool {
        !searchTerms.isEmpty || !speakerFilter.isEmpty
    }

    /// 検索と話者の絞り込みに合う発言。
    var visibleTurns: [Turn] {
        let terms = searchTerms
        return turns.filter { turn in
            (speakerFilter.isEmpty || speakerFilter.contains(turn.speakerKey))
                && terms.allSatisfy { term in
                    // 英語の発言は、日本語訳でも探せる。
                    [turn.text, turn.translation ?? ""].contains { Self.range(of: term, in: $0, from: $0.startIndex) != nil }
                }
        }
    }

    func clearFilters() {
        searchText = ""
        speakerFilter = []
    }

    /// 検索の語に色を付けた発言。
    func highlighted(_ text: String) -> AttributedString {
        var attributed = AttributedString(text)
        for term in searchTerms {
            var start = text.startIndex
            while let range = Self.range(of: term, in: text, from: start) {
                if let attributedRange = Range(range, in: attributed) {
                    attributed[attributedRange].backgroundColor = Color.yellow.opacity(0.45)
                }
                start = range.upperBound
            }
        }
        return attributed
    }

    /// 大文字・小文字、全角・半角の違いは無視して探す。
    private static func range(of term: String, in text: String, from start: String.Index) -> Range<String.Index>? {
        text.range(of: term, options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive], range: start..<text.endIndex)
    }

    func color(for key: String) -> Color {
        guard let transcript, let index = transcript.speakers.firstIndex(where: { $0.key == key }) else { return .secondary }
        if transcript.speakers[index].isMe { return .red }
        let palette: [Color] = [.blue, .orange, .green, .purple, .pink, .teal, .brown, .indigo]
        let others = transcript.speakers.filter { !$0.isMe }
        let position = others.firstIndex { $0.key == key } ?? index
        return palette[position % palette.count]
    }

    // MARK: 編集

    /// 話者に名前をつける。声紋があり、登録を選んだときは保存して、次の会議から自動でその名前にする。
    func rename(_ key: String, to newName: String, registersVoiceprint: Bool) {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, var transcript, let index = transcript.speakers.firstIndex(where: { $0.key == key }) else { return }

        var speaker = transcript.speakers[index]
        if speaker.isMe { Preferences.ownSpeakerName = name }
        if let live {
            // 収録中の文字起こしは保存しない。名前と声紋は LiveTranscriber が持つ。
            live.rename(key, to: name, registersVoiceprint: registersVoiceprint)
            return
        }
        speaker.name = name
        if !speaker.isMe, registersVoiceprint, let embedding = speaker.embedding {
            let id = VoiceprintStore.shared.register(name: name, embedding: embedding, existingID: speaker.voiceprintID)
            speaker.voiceprintID = id
            let videoURL = videoURL
            let snapshot = transcript
            Task { await VoiceprintStore.shared.attachSample(to: id, from: videoURL, transcript: snapshot, speakerKey: key) }
        }
        transcript.speakers[index] = speaker
        save(transcript)
    }

    /// 発言の話者を付け替える（話者分離の聞き間違いを直す）。
    func reassign(_ turn: Turn, to key: String) {
        guard !isLive, var transcript else { return }
        let ids = Set(turn.segmentIDs)
        for index in transcript.segments.indices where ids.contains(transcript.segments[index].id) {
            transcript.segments[index].speakerKey = key
        }
        save(transcript)
    }

    // MARK: 日本語訳（Issue #33）

    /// まだ訳のない英語の発言があるか。
    var needsTranslation: Bool {
        guard !isLive, let transcript, TranscriptTranslator.unavailableReason == nil else { return false }
        return !TranscriptTranslator.pendingIndices(in: transcript).isEmpty
    }

    @Published private(set) var isTranslating = false

    #if canImport(Translation) && compiler(>=6.2)
    @available(macOS 26, *)
    func translate(using session: TranslationSession) async {
        guard !isLive, var transcript, !isTranslating else { return }
        isTranslating = true
        defer { isTranslating = false }
        do {
            let count = try await TranscriptTranslator.translate(&transcript, using: session)
            // 訳している間に話者の名前などが変わっていたら、そちらに訳だけを重ねる。
            if var latest = self.transcript {
                let translations = Dictionary(uniqueKeysWithValues: transcript.segments.compactMap { segment in
                    segment.translation.map { (segment.id, $0) }
                })
                for index in latest.segments.indices where latest.segments[index].translation == nil {
                    latest.segments[index].translation = translations[latest.segments[index].id]
                }
                save(latest)
            }
            HUDPresenter.show("\(count) 件の英語の発言を訳しました", symbolName: "character.bubble.fill")
        } catch is CancellationError {
            return
        } catch {
            AlertPresenter.showError(error, title: "英語の発言を訳せませんでした")
        }
    }
    #endif

    private func save(_ transcript: Transcript) {
        self.transcript = transcript
        HistoryStore.shared.saveTranscript(transcript, for: videoURL)
    }

    // MARK: 書き出し

    var title: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy/MM/dd HH:mm"
        if let live {
            return "会議の記録（収録中・" + formatter.string(from: live.startDate ?? Date()) + " 開始）"
        }
        let date = (try? videoURL.resourceValues(forKeys: [.creationDateKey]))?.creationDate
        return "会議の記録" + (date.map { "（\(formatter.string(from: $0))）" } ?? "")
    }

    func copyAll() {
        guard let transcript else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(transcript.exported(as: .text, title: title), forType: .string)
        HUDPresenter.show("文字起こしをコピーしました", symbolName: "doc.on.doc.fill")
    }

    func export(_ format: Transcript.ExportFormat) {
        guard let transcript else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = (isLive ? "会議の記録" : videoURL.deletingPathExtension().lastPathComponent) + "." + format.fileExtension
        panel.allowedContentTypes = [UTType(filenameExtension: format.fileExtension) ?? .plainText]
        panel.directoryURL = Preferences.lastSaveDirectory
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try transcript.exported(as: format, title: title).write(to: url, atomically: true, encoding: .utf8)
            if !isLive { HistoryStore.shared.recordExport(url, from: videoURL) }
            Preferences.lastSaveDirectory = url.deletingLastPathComponent()
            HUDPresenter.show("書き出しました", symbolName: "checkmark.circle.fill")
        } catch {
            AlertPresenter.showError(error, title: "書き出せませんでした")
        }
    }
}

struct TranscriptView: View {

    @ObservedObject var model: TranscriptViewModel
    @ObservedObject var coordinator = TranscriptionCoordinator.shared

    @State private var editingKey: String?
    @State private var draftName = ""
    @State private var registersVoiceprint = true
    @State private var confirmsRedo = false
    @State private var isSummaryExpanded = true
    @FocusState private var isSearchFocused: Bool

    init(model: TranscriptViewModel) {
        self.model = model
        #if DEBUG
        if CommandLine.arguments.contains("--debug-transcript-summary-collapsed") {
            _isSummaryExpanded = State(initialValue: false)
        }
        #endif
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
        }
        .frame(minWidth: model.isLive ? 380 : 520, minHeight: 420)
    }

    private var job: TranscriptionCoordinator.Job? {
        coordinator.job(for: model.videoURL)
    }

    private var isSummarizing: Bool {
        coordinator.isSummarizing(model.videoURL)
    }

    @ViewBuilder
    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.title).font(.system(size: 14, weight: .semibold))
                    if let transcript = model.transcript {
                        Text("\(transcript.engine)・\(TranscriptionLanguage(rawValue: transcript.language)?.title ?? transcript.language)")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if model.transcript != nil, job == nil {
                    Button {
                        model.copyAll()
                    } label: {
                        Label("コピー", systemImage: "doc.on.doc")
                    }
                    if !model.isLive {
                        Button {
                            ConsultationWindowController.show(model: model)
                        } label: {
                            Label("相談…", systemImage: "bubble.left.and.text.bubble.right")
                        }
                        .help("この会議の内容について Copilot に相談する")
                    }
                    Menu {
                        ForEach(Transcript.ExportFormat.allCases) { format in
                            Button(format.title) { model.export(format) }
                        }
                    } label: {
                        Label("書き出す", systemImage: "square.and.arrow.up")
                    }
                    .fixedSize()
                    if model.needsTranslation {
                        TranslateButton(model: model)
                    }
                    if !model.isLive {
                        Button {
                            confirmsRedo = true
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .help("文字起こしをやり直す（名前をつけた話者や直した内容は消えます）")
                    }
                }
            }

            if let transcript = model.transcript, !transcript.speakers.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(transcript.speakers) { speaker in
                            speakerChip(speaker)
                        }
                    }
                }
                Text(model.isLive
                     ? "名前をクリックすると変えられます。相手の声は、約 20〜30 秒ごとに聞き分け直します（最初の結果が出るまでは「相手」）。声紋もここで覚えられます。"
                     : "名前をクリックすると変えられます。相手に名前をつけると声紋を覚え、次の会議から自動でその名前になります。")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }

            if job == nil, let transcript = model.transcript, !transcript.segments.isEmpty {
                filterBar(transcript)
            }

            if let notes = model.transcript?.notes, !notes.isEmpty {
                ForEach(notes, id: \.self) { note in
                    Label(note, systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                }
            }
        }
        .padding(12)
        .confirmationDialog("文字起こしをやり直しますか？", isPresented: $confirmsRedo, titleVisibility: .visible) {
            Button("やり直す", role: .destructive) { TranscriptionCoordinator.shared.transcribe(model.videoURL) }
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text("つけた名前（登録した声紋は残ります）や、付け替えた話者は元に戻ります。")
        }
    }

    /// 検索欄・話者の絞り込み・件数。
    private func filterBar(_ transcript: Transcript) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("発言を検索", text: $model.searchText)
                    .textFieldStyle(.plain)
                    .focused($isSearchFocused)
                    .onExitCommand { model.searchText = "" }
                if !model.searchText.isEmpty {
                    Button { model.searchText = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("検索をやめる")
                }
            }
            .font(.system(size: 12))
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .frame(maxWidth: 260)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(0.06)))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(isSearchFocused ? Color.accentColor.opacity(0.7) : Color.primary.opacity(0.1))
            )
            .help("空白で区切ると、すべての語を含む発言に絞り込みます")
            .background(
                // ⌘F で検索欄へ。
                Button("") { isSearchFocused = true }
                    .keyboardShortcut("f", modifiers: .command)
                    .hidden()
            )

            Menu {
                Button("すべての話者") { model.speakerFilter = [] }
                    .disabled(model.speakerFilter.isEmpty)
                Divider()
                ForEach(transcript.speakers) { speaker in
                    Toggle(speaker.name, isOn: Binding(
                        get: { model.speakerFilter.contains(speaker.key) },
                        set: { isOn in
                            if isOn { model.speakerFilter.insert(speaker.key) } else { model.speakerFilter.remove(speaker.key) }
                        }
                    ))
                }
            } label: {
                Label(speakerFilterTitle(transcript), systemImage: "person.2")
            }
            .fixedSize()
            .help("選んだ人の発言だけを出します（いくつでも選べます）")

            Spacer(minLength: 0)

            if model.isFiltering {
                Text("\(model.visibleTurns.count) / \(model.turns.count) 件")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.secondary)
                Button("解除") { model.clearFilters() }
                    .controlSize(.small)
                    .help("検索と話者の絞り込みをやめて、すべての発言を出す")
            }
        }
    }

    private func speakerFilterTitle(_ transcript: Transcript) -> String {
        let names = transcript.speakers.filter { model.speakerFilter.contains($0.key) }.map(\.name)
        switch names.count {
        case 0:  return "すべての話者"
        case 1:  return names[0]
        default: return "\(names[0]) ほか \(names.count - 1) 人"
        }
    }

    private func speakerChip(_ speaker: Transcript.Speaker) -> some View {
        Button {
            draftName = speaker.name
            registersVoiceprint = speaker.embedding != nil
            editingKey = speaker.key
        } label: {
            HStack(spacing: 5) {
                Circle().fill(model.color(for: speaker.key)).frame(width: 8, height: 8)
                Text(speaker.name).font(.system(size: 12, weight: .medium))
                if speaker.voiceprintID != nil {
                    Image(systemName: "waveform.badge.checkmark")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .help("声紋を登録済み")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Capsule().fill(Color.primary.opacity(0.06)))
            // 話者で絞り込んでいるときは、出していない人を薄くする。
            .opacity(model.speakerFilter.isEmpty || model.speakerFilter.contains(speaker.key) ? 1 : 0.4)
        }
        .buttonStyle(.plain)
        .popover(isPresented: Binding(
            get: { editingKey == speaker.key },
            set: { if !$0 { editingKey = nil } }
        )) {
            VStack(alignment: .leading, spacing: 10) {
                Text(speaker.isMe ? "自分の名前" : "この話者の名前").font(.system(size: 12, weight: .semibold))
                TextField("名前", text: $draftName)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 240)
                    .onSubmit { commitRename(speaker) }
                if speaker.isMe {
                    Text("マイクの声です。次からもこの名前を使います。")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                } else if speaker.embedding != nil {
                    Toggle("声紋を覚えて、次の会議から自動でこの名前にする", isOn: $registersVoiceprint)
                        .font(.system(size: 11))
                }
                HStack {
                    Spacer()
                    Button("キャンセル") { editingKey = nil }
                    Button("OK") { commitRename(speaker) }
                        .keyboardShortcut(.defaultAction)
                }
            }
            .padding(14)
        }
    }

    private func commitRename(_ speaker: Transcript.Speaker) {
        model.rename(speaker.key, to: draftName, registersVoiceprint: registersVoiceprint)
        editingKey = nil
    }

    @ViewBuilder
    private var content: some View {
        if let job {
            VStack(spacing: 12) {
                Spacer()
                Text(job.phase + "…").font(.system(size: 13, weight: .medium))
                if let progress = job.progress {
                    ProgressView(value: progress).frame(width: 280)
                    Text("\(Int(progress * 100))%").font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                } else {
                    ProgressView().controlSize(.small)
                }
                Text("Mac の中だけで処理しています。このウィンドウを閉じても続きます。")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                Button("中止") { TranscriptionCoordinator.shared.cancel(model.videoURL) }
                Spacer()
            }
            .frame(maxWidth: .infinity)
        } else if let transcript = model.transcript {
            if transcript.segments.isEmpty, model.isLive {
                emptyMessage("まだ聞き取れていません。", detail: "話し始めると、ここに出ます。")
            } else if transcript.segments.isEmpty {
                emptyMessage("発言が見つかりませんでした。", detail: "音が小さすぎるか、設定の言語（\(TranscriptionLanguage(rawValue: transcript.language)?.title ?? transcript.language)）と違う言葉の可能性があります。")
            } else if model.visibleTurns.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Text("条件に合う発言はありません。").font(.system(size: 13, weight: .medium))
                    Text("検索の語や、選んだ話者を変えてみてください。").font(.system(size: 11)).foregroundStyle(.secondary)
                    Button("絞り込みを解除") { model.clearFilters() }
                        .padding(.top, 4)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
                .padding()
            } else {
                turnList(transcript)
            }
        } else {
            VStack(spacing: 12) {
                Spacer()
                Image(systemName: "text.bubble").font(.system(size: 32)).foregroundStyle(.secondary)
                Text("この動画はまだ文字起こししていません").font(.system(size: 13, weight: .medium))
                Text(emptyTranscriptDescription)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button("文字起こしを始める") { TranscriptionCoordinator.shared.transcribe(model.videoURL) }
                    .buttonStyle(.borderedProminent)
                Spacer()
            }
            .frame(maxWidth: .infinity)
            .padding()
        }
    }

    private var emptyTranscriptDescription: String {
        if Preferences.summarizesTranscript, TranscriptSummarizer.isAvailable {
            return "\(SpeechEngine.name) で書き起こし、相手の声は \(SpeakerDiarizer.engineName) で話者ごとに分け、重要事項と TODO もまとめます。\nすべて Mac の中だけで処理し、外へ送りません。"
        }
        return "\(SpeechEngine.name) で書き起こし、相手の声は \(SpeakerDiarizer.engineName) で話者ごとに分けます。\nどちらも Mac の中だけで処理し、音声を外へ送りません。"
    }

    private func emptyMessage(_ title: String, detail: String) -> some View {
        VStack(spacing: 8) {
            Spacer()
            Text(title).font(.system(size: 13, weight: .medium))
            Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .padding()
    }

    @ViewBuilder
    private func summarySection(_ transcript: Transcript) -> some View {
        if isSummarizing {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("重要事項と TODO のサマリーを作っています…")
                    .font(.system(size: 12, weight: .medium))
                Spacer()
                Button("中止") { TranscriptionCoordinator.shared.cancelSummary(model.videoURL) }
                    .controlSize(.small)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(0.04))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.09))
            )
        } else if let summary = transcript.summary {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Button {
                        isSummaryExpanded.toggle()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: isSummaryExpanded ? "chevron.down" : "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 12)
                            Image(systemName: "sparkles")
                                .font(.system(size: 11))
                                .foregroundStyle(.purple)
                            Text("サマリー")
                                .font(.system(size: 12, weight: .semibold))
                            if !isSummaryExpanded {
                                Text("重要事項 \(summary.keyPoints.count) 件・TODO \(summary.todos.count) 件")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if TranscriptSummarizer.isAvailable {
                        Button {
                            TranscriptionCoordinator.shared.summarize(model.videoURL)
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 11))
                        }
                        .buttonStyle(.borderless)
                        .help("サマリーを作り直す（話者の名前を変えたあとなどに使えます）")
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)

                if isSummaryExpanded {
                    Divider().opacity(0.6)
                    VStack(alignment: .leading, spacing: 10) {
                        summaryGroup(
                            title: "重要事項",
                            symbolName: "star.fill",
                            tint: .orange,
                            marker: "•",
                            items: summary.keyPoints
                        )
                        summaryGroup(
                            title: "TODO",
                            symbolName: "checklist",
                            tint: .blue,
                            marker: "□",
                            items: summary.todos
                        )
                    }
                    .padding(12)
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(0.04))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.09))
            )
        } else if TranscriptSummarizer.isAvailable {
            HStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .font(.system(size: 11))
                    .foregroundStyle(.purple)
                Text("重要事項と TODO のサマリーを作成できます")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("サマリーを作成") {
                    TranscriptionCoordinator.shared.summarize(model.videoURL)
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(0.04))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.09))
            )
        }
    }

    private func summaryGroup(
        title: String,
        symbolName: String,
        tint: Color,
        marker: String,
        items: [String]
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Image(systemName: symbolName)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            if items.isEmpty {
                Text("なし")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 4)
            } else {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(marker)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Text(item)
                            .font(.system(size: 12.5))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.leading, 2)
                }
            }
        }
    }

    private func turnList(_ transcript: Transcript) -> some View {
        ScrollViewReader { proxy in
            turnScroll(transcript)
                // 収録中は、新しい発言や話している途中の文の伸びを、いちばん下で追いかける（絞り込み中は動かさない）。
                .onChange(of: model.turns.last.map { "\($0.id)\($0.text.count)" }) { _ in
                    if model.isLive, !model.isFiltering { proxy.scrollTo("bottom", anchor: .bottom) }
                }
        }
    }

    private func turnScroll(_ transcript: Transcript) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                if !model.isLive { summarySection(transcript) }

                ForEach(model.visibleTurns) { turn in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Group {
                            if model.isLive {
                                Text(Transcript.clock(turn.start)).foregroundStyle(.secondary)
                            } else {
                                Button(Transcript.clock(turn.start)) {
                                    VideoEditorWindowController.present(url: model.videoURL, at: turn.start)
                                }
                                .buttonStyle(.link)
                                .help("動画エディタでこの位置を開く")
                            }
                        }
                        .font(.system(size: 11, design: .monospaced))
                        .frame(width: 58, alignment: .trailing)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(transcript.speakerName(for: turn.speakerKey))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(model.color(for: turn.speakerKey))
                            Text(model.searchTerms.isEmpty ? AttributedString(turn.text) : model.highlighted(turn.text))
                                .font(.system(size: 13))
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                            if let translation = turn.translation {
                                // 日英併記。英語の下に日本語訳を小さく出す。
                                HStack(alignment: .firstTextBaseline, spacing: 4) {
                                    Text("訳")
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 3)
                                        .overlay(RoundedRectangle(cornerRadius: 3).stroke(Color.secondary.opacity(0.5)))
                                    Text(model.searchTerms.isEmpty ? AttributedString(translation) : model.highlighted(translation))
                                        .font(.system(size: 12))
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .contextMenu {
                        Button("この人の発言だけ表示") { model.speakerFilter = [turn.speakerKey] }
                        if !model.isLive {
                            Menu("話者を変更") {
                                ForEach(transcript.speakers) { speaker in
                                    Button(speaker.name) { model.reassign(turn, to: speaker.key) }
                                        .disabled(speaker.key == turn.speakerKey)
                                }
                            }
                        }
                    }
                }
                Color.clear.frame(height: 1).id("bottom")
            }
            .padding(14)
        }
    }
}

/// 「英語に訳をつける」ボタン。翻訳の言語データが入っていなければ、ダウンロードの確認を出してから訳す。
private struct TranslateButton: View {
    @ObservedObject var model: TranscriptViewModel

    var body: some View {
        #if canImport(Translation) && compiler(>=6.2)
        if #available(macOS 26, *) {
            TranslateButtonBody(model: model)
        }
        #endif
    }
}

#if canImport(Translation) && compiler(>=6.2)
@available(macOS 26, *)
private struct TranslateButtonBody: View {
    @ObservedObject var model: TranscriptViewModel
    @State private var configuration: TranslationSession.Configuration?

    var body: some View {
        Button {
            if configuration == nil {
                configuration = .init(source: TranscriptTranslator.source, target: TranscriptTranslator.target)
            } else {
                configuration?.invalidate()
            }
        } label: {
            Label(model.isTranslating ? "訳しています…" : "和訳", systemImage: "character.bubble")
        }
        .fixedSize()
        .disabled(model.isTranslating)
        .help("英語の発言に日本語訳をつける（初回は翻訳用の言語データのダウンロードを確認します）")
        .translationTask(configuration) { session in
            await model.translate(using: session)
        }
    }
}
#endif

/// 文字起こしのウィンドウ。動画ごとに 1 つ。
@MainActor
final class TranscriptWindowController: NSWindowController, NSWindowDelegate {

    private static var controllers: [URL: TranscriptWindowController] = [:]

    private let model: TranscriptViewModel

    static func isOpen(for url: URL) -> Bool {
        controllers[url.standardizedFileURL] != nil
    }

    /// 開く。まだ文字起こししておらず処理中でもなければ、文字起こしを始める。
    static func show(for url: URL, startsIfNeeded: Bool = false) {
        let key = url.standardizedFileURL
        if startsIfNeeded,
           HistoryStore.shared.loadTranscript(for: key) == nil,
           TranscriptionCoordinator.shared.job(for: key) == nil {
            TranscriptionCoordinator.shared.transcribe(key)
        }

        let controller = controllers[key] ?? {
            let controller = TranscriptWindowController(url: key)
            controllers[key] = controller
            return controller
        }()
        NSApp.activate(ignoringOtherApps: true)
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    static func reload(for url: URL) {
        controllers[url.standardizedFileURL]?.model.reload()
    }

    private init(url: URL) {
        model = TranscriptViewModel(videoURL: url)
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 620, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "文字起こし"
        window.subtitle = url.lastPathComponent
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: TranscriptView(model: model))
        window.setContentSize(CGSize(width: 620, height: 640))
        window.center()
        super.init(window: window)
        window.delegate = self
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func windowWillClose(_ notification: Notification) {
        Self.controllers[model.videoURL] = nil
    }
}

/// 動画エディタのツールバーに置く「文字起こし」ボタン。処理中は進み具合を出す。
struct TranscriptToolbarButton: View {

    let videoURL: URL
    @ObservedObject private var coordinator = TranscriptionCoordinator.shared

    var body: some View {
        Button {
            TranscriptWindowController.show(for: videoURL, startsIfNeeded: true)
        } label: {
            if let job = coordinator.job(for: videoURL) {
                Label(job.progress.map { "文字起こし中 \(Int($0 * 100))%" } ?? "文字起こし中…", systemImage: "waveform")
            } else {
                Label("文字起こし", systemImage: "text.bubble")
            }
        }
        .fixedSize()
        .instantTooltip(
            title: "文字起こし",
            detail: "話した内容を書き起こし、相手の声は話者ごとに分けます。Mac の中だけで処理します。"
        )
    }
}
