import AppKit
import SwiftUI

/// 設定の実体。UserDefaults との読み書きをまとめ、変更をすぐ反映させる。
@MainActor
final class SettingsModel: ObservableObject {

    @Published var areaHotKey: KeyCombo? {
        didSet {
            guard areaHotKey != oldValue else { return }
            Preferences.hotKey = areaHotKey
            areaHotKeyFailed = !CaptureCoordinator.shared.applyHotKey(areaHotKey, for: .areaCapture)
        }
    }

    @Published var windowHotKey: KeyCombo? {
        didSet {
            guard windowHotKey != oldValue else { return }
            Preferences.windowHotKey = windowHotKey
            windowHotKeyFailed = !CaptureCoordinator.shared.applyHotKey(windowHotKey, for: .windowCapture)
        }
    }

    @Published var textHotKey: KeyCombo? {
        didSet {
            guard textHotKey != oldValue else { return }
            Preferences.textRecognitionHotKey = textHotKey
            textHotKeyFailed = !CaptureCoordinator.shared.applyHotKey(textHotKey, for: .textRecognition)
        }
    }

    @Published var recordingHotKey: KeyCombo? {
        didSet {
            guard recordingHotKey != oldValue else { return }
            Preferences.recordingHotKey = recordingHotKey
            recordingHotKeyFailed = !CaptureCoordinator.shared.applyHotKey(recordingHotKey, for: .screenRecording)
        }
    }

    @Published var overlayHotKey: KeyCombo? {
        didSet {
            guard overlayHotKey != oldValue else { return }
            Preferences.overlayHotKey = overlayHotKey
            overlayHotKeyFailed = !CaptureCoordinator.shared.applyHotKey(overlayHotKey, for: .screenOverlay)
        }
    }

    @Published var consultationHotKey: KeyCombo? {
        didSet {
            guard consultationHotKey != oldValue else { return }
            Preferences.consultationHotKey = consultationHotKey
            consultationHotKeyFailed = !CaptureCoordinator.shared.applyHotKey(consultationHotKey, for: .consultation)
        }
    }

    @Published var liveTranscription: Bool {
        didSet { Preferences.liveTranscription = liveTranscription }
    }

    @Published var overlayColor: NSColor {
        didSet {
            Preferences.overlayColor = overlayColor
            OverlayCoordinator.shared.applyStylePreferences()
        }
    }

    @Published var overlayLineWidth: CGFloat {
        didSet {
            Preferences.overlayLineWidth = overlayLineWidth
            OverlayCoordinator.shared.applyStylePreferences()
        }
    }

    @Published var overlayDefaultTool: OverlayTool {
        didSet { Preferences.overlayDefaultTool = overlayDefaultTool }
    }

    @Published var afterCaptureAction: AfterCaptureAction {
        didSet { Preferences.afterCaptureAction = afterCaptureAction }
    }

    @Published var addsShadowByDefault: Bool {
        didSet { Preferences.addsShadowByDefault = addsShadowByDefault }
    }

    @Published var roundsCornersByDefault: Bool {
        didSet { Preferences.roundsCornersByDefault = roundsCornersByDefault }
    }

    @Published var closesEditorOnCopyOrSave: Bool {
        didSet { Preferences.closesEditorOnCopyOrSave = closesEditorOnCopyOrSave }
    }

    @Published var historyRetention: HistoryRetention {
        didSet {
            guard historyRetention != oldValue else { return }
            Preferences.historyRetention = historyRetention
            // 期間を短くした（または保存しないに変えた）ときは、その場で削除する。
            HistoryStore.shared.purgeExpired()
        }
    }

    @Published var videoHistoryRetention: HistoryRetention {
        didSet {
            guard videoHistoryRetention != oldValue else { return }
            Preferences.videoHistoryRetention = videoHistoryRetention
            HistoryStore.shared.purgeExpired()
        }
    }

    // MARK: 保存先

    /// 実際に使っている保存先（選んだフォルダが見つからなければ既定の場所）。
    @Published private(set) var imageSaveDirectory = HistoryStore.shared.imageDirectory
    @Published private(set) var videoSaveDirectory = HistoryStore.shared.videoDirectory

    func saveDirectory(for kind: HistoryItemKind) -> URL {
        kind == .image ? imageSaveDirectory : videoSaveDirectory
    }

    func usesDefaultSaveDirectory(for kind: HistoryItemKind) -> Bool {
        saveDirectory(for: kind).standardizedFileURL == HistoryStore.shared.defaultDirectory.standardizedFileURL
    }

    /// フォルダを選ばせて保存先を変える。
    func chooseSaveDirectory(for kind: HistoryItemKind) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "ここに保存"
        panel.message = kind == .image ? "画像の保存先を選んでください" : "動画の保存先を選んでください"
        panel.directoryURL = saveDirectory(for: kind)
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        changeSaveDirectory(for: kind, to: url)
    }

    func resetSaveDirectory(for kind: HistoryItemKind) {
        changeSaveDirectory(for: kind, to: nil)
    }

    /// - Parameter url: nil なら既定の場所に戻す。
    private func changeSaveDirectory(for kind: HistoryItemKind, to url: URL?) {
        let store = HistoryStore.shared
        let destination = url ?? store.defaultDirectory
        guard destination.standardizedFileURL != saveDirectory(for: kind).standardizedFileURL else { return }

        // 今あるファイルを持っていくか聞く。持っていかなければ元の場所に残り、履歴には出なくなる。
        let noun = kind == .image ? "画像" : "動画"
        let count = store.itemCount(of: kind)
        var movesExisting = false
        if count > 0 {
            let alert = NSAlert()
            alert.messageText = "今ある\(noun) \(count) 件も新しい保存先へ移動しますか？"
            alert.informativeText = "移動しない場合、それらのファイルは元の場所に残り、履歴には表示されなくなります。"
            alert.addButton(withTitle: "移動する")
            alert.addButton(withTitle: "移動しない")
            alert.addButton(withTitle: "キャンセル")
            switch alert.runModal() {
            case .alertFirstButtonReturn:  movesExisting = true
            case .alertSecondButtonReturn: movesExisting = false
            default:                       return
            }
        }

        Preferences.setSaveDirectory(url, for: kind)
        refreshSaveDirectories()

        guard movesExisting else {
            store.reload()
            return
        }
        HUDPresenter.show("\(noun)を移動しています…", symbolName: "folder.fill")
        Task { @MainActor in
            let result = await store.moveItems(of: kind, to: destination)
            if result.failed > 0 {
                HUDPresenter.show("\(result.moved) 件を移動しました（\(result.failed) 件は移動できませんでした）",
                                  symbolName: "exclamationmark.triangle.fill", duration: 2.4)
            } else {
                HUDPresenter.show("\(result.moved) 件を移動しました", symbolName: "checkmark.circle.fill")
            }
        }
    }

    private func refreshSaveDirectories() {
        imageSaveDirectory = HistoryStore.shared.imageDirectory
        videoSaveDirectory = HistoryStore.shared.videoDirectory
    }

    // MARK: 収録

    @Published var recordingQuality: RecordingQuality {
        didSet { Preferences.recordingQuality = recordingQuality }
    }

    @Published var recordingSound: RecordingSoundChoice {
        didSet { RecordingSoundChoice.current = recordingSound }
    }

    /// MicrophoneChoice の値（使わない／既定／機器の ID）。
    @Published var microphone: String {
        didSet { MicrophoneChoice.current = microphone }
    }

    @Published var showsCursorInRecording: Bool {
        didSet { Preferences.showsCursorInRecording = showsCursorInRecording }
    }

    @Published var recordingCountdown: Bool {
        didSet { Preferences.recordingCountdown = recordingCountdown }
    }

    let microphones = MicrophoneCapture.availableDevices()

    var recordingSizeEstimate: String {
        // ウィンドウの大きさで変わるので、ここでは大きなウィンドウのときの上限を出す。
        recordingQuality.sizeEstimateDescription(
            pixelSize: nil,
            systemAudio: recordingSound != .none,
            microphone: microphone != MicrophoneChoice.off
        )
    }

    // MARK: 会議・文字起こし

    @Published var detectsMeetings: Bool {
        didSet {
            Preferences.detectsMeetings = detectsMeetings
            MeetingDetector.shared.applyPreference()
        }
    }

    @Published var mutedMeetingServices: Set<MeetingService> {
        didSet { Preferences.mutedMeetingServices = mutedMeetingServices }
    }

    func asksForMeetings(of service: MeetingService) -> Binding<Bool> {
        Binding(
            get: { !self.mutedMeetingServices.contains(service) },
            set: { asks in
                if asks { self.mutedMeetingServices.remove(service) } else { self.mutedMeetingServices.insert(service) }
            }
        )
    }

    @Published var autoTranscription: AutoTranscription {
        didSet { Preferences.autoTranscription = autoTranscription }
    }

    @Published var transcriptionLanguage: TranscriptionLanguage {
        didSet { Preferences.transcriptionLanguage = transcriptionLanguage }
    }

    @Published var summarizesTranscript: Bool {
        didSet { Preferences.summarizesTranscript = summarizesTranscript }
    }

    @Published var translatesEnglish: Bool {
        didSet { Preferences.translatesEnglish = translatesEnglish }
    }

    @Published var usesScreenVocabulary: Bool {
        didSet { Preferences.usesScreenVocabulary = usesScreenVocabulary }
    }

    @Published var separatesSpeakers: Bool {
        didSet { Preferences.separatesSpeakers = separatesSpeakers }
    }

    @Published var ownSpeakerName: String {
        didSet { Preferences.ownSpeakerName = ownSpeakerName }
    }

    @Published var copilotURL: String {
        didSet { Preferences.copilotURL = copilotURL }
    }

    @Published var copilotModel: String {
        didSet { Preferences.copilotModel = copilotModel }
    }

    @Published var consultationPreamble: String {
        didSet { Preferences.consultationPreamble = consultationPreamble }
    }

    @Published var imageFormat: ImageFormat {
        didSet { Preferences.imageFormat = imageFormat }
    }

    @Published var jpegQuality: CGFloat {
        didSet { Preferences.jpegQuality = jpegQuality }
    }

    /// 他のアプリが同じキーを押さえていて登録できなかった場合に true。
    @Published var areaHotKeyFailed = false
    @Published var windowHotKeyFailed = false
    @Published var textHotKeyFailed = false
    @Published var recordingHotKeyFailed = false
    @Published var overlayHotKeyFailed = false
    @Published var consultationHotKeyFailed = false

    @Published var launchAtLogin: Bool {
        didSet {
            guard launchAtLogin != oldValue else { return }
            do {
                try LoginItemManager.setEnabled(launchAtLogin)
                loginItemMessage = message(for: LoginItemManager.state)
            } catch {
                // 失敗したらトグルを元に戻す。
                launchAtLogin = oldValue
                loginItemMessage = "登録できませんでした: \(error.localizedDescription)"
            }
        }
    }

    @Published var loginItemMessage: String?

    init() {
        launchAtLogin = LoginItemManager.state.isOn
        loginItemMessage = nil
        areaHotKey = Preferences.hotKey
        windowHotKey = Preferences.windowHotKey
        textHotKey = Preferences.textRecognitionHotKey
        recordingHotKey = Preferences.recordingHotKey
        overlayHotKey = Preferences.overlayHotKey
        consultationHotKey = Preferences.consultationHotKey
        liveTranscription = Preferences.liveTranscription
        overlayColor = Preferences.overlayColor
        overlayLineWidth = Preferences.overlayLineWidth
        overlayDefaultTool = Preferences.overlayDefaultTool
        afterCaptureAction = Preferences.afterCaptureAction
        addsShadowByDefault = Preferences.addsShadowByDefault
        roundsCornersByDefault = Preferences.roundsCornersByDefault
        closesEditorOnCopyOrSave = Preferences.closesEditorOnCopyOrSave
        historyRetention = Preferences.historyRetention
        videoHistoryRetention = Preferences.videoHistoryRetention
        recordingQuality = Preferences.recordingQuality
        recordingSound = RecordingSoundChoice.current
        microphone = MicrophoneChoice.current
        showsCursorInRecording = Preferences.showsCursorInRecording
        recordingCountdown = Preferences.recordingCountdown
        detectsMeetings = Preferences.detectsMeetings
        mutedMeetingServices = Preferences.mutedMeetingServices
        autoTranscription = Preferences.autoTranscription
        transcriptionLanguage = Preferences.transcriptionLanguage
        summarizesTranscript = Preferences.summarizesTranscript
        translatesEnglish = Preferences.translatesEnglish
        usesScreenVocabulary = Preferences.usesScreenVocabulary
        separatesSpeakers = Preferences.separatesSpeakers
        ownSpeakerName = Preferences.ownSpeakerName
        copilotURL = Preferences.copilotURL
        copilotModel = Preferences.copilotModel
        consultationPreamble = Preferences.consultationPreamble
        imageFormat = Preferences.imageFormat
        jpegQuality = Preferences.jpegQuality
        loginItemMessage = message(for: LoginItemManager.state)
    }

    /// 登録先が今のアプリと食い違っていれば、今の場所に更新する。
    func fixLoginItemPath() {
        try? LoginItemManager.refreshPath()
        loginItemMessage = message(for: LoginItemManager.state)
    }

    var loginItemNeedsPathFix: Bool {
        if case .pathMismatch = LoginItemManager.state { return true }
        return false
    }

    /// この画面にある設定をすべて既定値へ戻す。
    func resetToDefaults() {
        areaHotKey = .defaultAreaCapture
        windowHotKey = .defaultWindowCapture
        textHotKey = .defaultTextRecognition
        recordingHotKey = .defaultScreenRecording
        overlayHotKey = .defaultScreenOverlay
        consultationHotKey = .defaultConsultation
        liveTranscription = true
        overlayColor = .systemRed
        overlayLineWidth = 5
        overlayDefaultTool = .freehand
        afterCaptureAction = .thumbnail
        addsShadowByDefault = false
        roundsCornersByDefault = false
        closesEditorOnCopyOrSave = true
        historyRetention = .default
        videoHistoryRetention = .defaultForVideo
        recordingQuality = .default
        recordingSound = .application
        microphone = MicrophoneChoice.off
        showsCursorInRecording = false
        recordingCountdown = true
        detectsMeetings = true
        mutedMeetingServices = []
        autoTranscription = .meetings
        transcriptionLanguage = .default
        summarizesTranscript = true
        translatesEnglish = true
        usesScreenVocabulary = true
        separatesSpeakers = true
        copilotURL = Preferences.defaultCopilotURL
        copilotModel = Preferences.defaultCopilotModel
        consultationPreamble = ConsultationPrompt.defaultPreamble
        imageFormat = .png
        jpegQuality = 0.9
    }

    private func message(for state: LoginItemManager.State) -> String? {
        switch state {
        case .pathMismatch(let registered):
            return "登録されている場所が今のアプリと違います（\(registered)）。"
        case .enabled where !LoginItemManager.isInApplicationsFolder:
            return "アプリを別の場所へ移すと自動起動が外れます。/Applications に置いておくのが確実です。"
        case .enabled, .disabled:
            return nil
        }
    }
}

/// ホットキー録音フィールドを SwiftUI に載せる。
struct HotKeyRecorder: NSViewRepresentable {

    @Binding var combo: KeyCombo?

    func makeNSView(context: Context) -> HotKeyRecorderView {
        let view = HotKeyRecorderView()
        view.combo = combo
        view.onChange = { combo = $0 }
        return view
    }

    func updateNSView(_ nsView: HotKeyRecorderView, context: Context) {
        nsView.combo = combo
        nsView.onChange = { combo = $0 }
    }
}

/// 設定のページ。左のサイドバーで切り替える。
enum SettingsPane: String, CaseIterable, Identifiable {
    case general, capture, overlay, recording, meeting, history

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general:   return "一般"
        case .capture:   return "撮影"
        case .overlay:   return "描き込み"
        case .recording: return "収録"
        case .meeting:   return "会議と文字起こし"
        case .history:   return "履歴と保存先"
        }
    }

    var symbolName: String {
        switch self {
        case .general:   return "gearshape.fill"
        case .capture:   return "camera.viewfinder"
        case .overlay:   return "pencil.tip"
        case .recording: return "record.circle"
        case .meeting:   return "person.2.wave.2.fill"
        case .history:   return "clock.arrow.circlepath"
        }
    }

    var tint: Color {
        switch self {
        case .general:   return .gray
        case .capture:   return .blue
        case .overlay:   return .green
        case .recording: return .red
        case .meeting:   return .purple
        case .history:   return .orange
        }
    }
}

struct SettingsView: View {

    @ObservedObject var model: SettingsModel
    @State var pane: SettingsPane

    @State private var showsResetConfirmation = false

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            detail
        }
        // タイトルバーの下までサイドバーを伸ばす（ウィンドウは fullSizeContentView）。
        .ignoresSafeArea()
        .frame(width: 720, height: 540)
        .confirmationDialog(
            "すべての設定をデフォルトに戻しますか？",
            isPresented: $showsResetConfirmation,
            titleVisibility: .visible
        ) {
            Button("デフォルトに戻す", role: .destructive) { model.resetToDefaults() }
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text("ホットキーや撮影後の挙動など、この画面の設定がすべて既定値に戻ります（保存先はそのままです）。")
        }
    }

    // MARK: サイドバー

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(SettingsPane.allCases) { item in
                SidebarRow(pane: item, isSelected: pane == item) { pane = item }
            }
            Spacer()
            Button {
                showsResetConfirmation = true
            } label: {
                Label("デフォルトに戻す", systemImage: "arrow.counterclockwise")
                    .font(.system(size: 11))
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.bottom, 14)
        }
        .padding(.top, 52)
        .padding(.horizontal, 10)
        .frame(width: 210)
        .frame(maxHeight: .infinity)
        .background(SidebarMaterial())
    }

    // MARK: ページ

    private var detail: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                SettingsIcon(pane: pane, size: 26)
                Text(pane.title)
                    .font(.system(size: 20, weight: .bold))
            }
            .padding(.horizontal, 28)
            .padding(.top, 46)
            .padding(.bottom, 2)

            Group {
                switch pane {
                case .general:   generalPage
                case .capture:   capturePage
                case .overlay:   overlayPage
                case .recording: recordingPage
                case .meeting:   meetingPage
                case .history:   historyPage
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var generalPage: some View {
        Form {
            Section("起動") {
                Toggle("Mac の起動時に Kiroku を自動起動する", isOn: $model.launchAtLogin)
                if let loginItemMessage = model.loginItemMessage {
                    HStack(alignment: .top, spacing: 6) {
                        Text(loginItemMessage)
                            .font(.caption)
                            .foregroundStyle(model.loginItemNeedsPathFix ? .orange : .secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if model.loginItemNeedsPathFix {
                            Button("今の場所に更新") { model.fixLoginItemPath() }
                                .buttonStyle(.link)
                                .font(.caption)
                        }
                    }
                }
            }

            Section {
                hotKeyRow(title: HotKeyAction.areaCapture.title, combo: $model.areaHotKey, failed: model.areaHotKeyFailed)
                hotKeyRow(title: HotKeyAction.windowCapture.title, combo: $model.windowHotKey, failed: model.windowHotKeyFailed)
                hotKeyRow(title: HotKeyAction.textRecognition.title, combo: $model.textHotKey, failed: model.textHotKeyFailed)
                hotKeyRow(title: HotKeyAction.screenRecording.title, combo: $model.recordingHotKey, failed: model.recordingHotKeyFailed)
                hotKeyRow(title: HotKeyAction.screenOverlay.title, combo: $model.overlayHotKey, failed: model.overlayHotKeyFailed)
                hotKeyRow(title: HotKeyAction.consultation.title, combo: $model.consultationHotKey, failed: model.consultationHotKeyFailed)
            } header: {
                Text("グローバルホットキー")
            } footer: {
                footnote("欄をクリックしてキーを押すと変更できます。Delete で割り当てなし、Esc でキャンセル。")
            }
        }
    }

    private var capturePage: some View {
        Form {
            Section("撮影したあと") {
                Picker("撮影後", selection: $model.afterCaptureAction) {
                    ForEach(AfterCaptureAction.allCases) { action in
                        Text(action.title).tag(action)
                    }
                }
                caption(model.afterCaptureAction.detail)
                Toggle("コピー・保存したらエディタを閉じる", isOn: $model.closesEditorOnCopyOrSave)
            }

            Section {
                Toggle("最初から影を付ける", isOn: $model.addsShadowByDefault)
                Toggle("最初から角を丸める", isOn: $model.roundsCornersByDefault)
            } header: {
                Text("見た目")
            } footer: {
                footnote("オフでも、エディタのツールバーのボタンでその 1 枚だけ切り替えられます。")
            }

            Section("画像の形式") {
                Picker("既定の形式", selection: $model.imageFormat) {
                    ForEach(ImageFormat.allCases) { format in
                        Text(format.title).tag(format)
                    }
                }
                if model.imageFormat == .jpeg {
                    LabeledContent("JPEG 画質") {
                        HStack {
                            Slider(value: $model.jpegQuality, in: 0.3...1.0)
                                .frame(width: 150)
                            Text("\(Int(model.jpegQuality * 100))%")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .frame(width: 36, alignment: .trailing)
                        }
                    }
                }
            }
        }
    }

    private var overlayPage: some View {
        Form {
            Section {
                HStack {
                    Text("線の色")
                    Spacer()
                    HStack(spacing: 6) {
                        ForEach(Array(EditorToolbarView.presetColors.enumerated()), id: \.offset) { _, color in
                            ColorSwatch(
                                color: color,
                                isSelected: model.overlayColor.isVisuallyEqual(to: color),
                                action: { model.overlayColor = color }
                            )
                        }
                        ColorPicker(
                            "色",
                            selection: Binding(
                                get: { Color(nsColor: model.overlayColor) },
                                set: { model.overlayColor = NSColor($0) }
                            ),
                            supportsOpacity: false
                        )
                        .labelsHidden()
                        .fixedSize()
                    }
                }

                HStack(spacing: 10) {
                    Text("線の太さ")
                    Spacer()
                    Capsule()
                        .fill(Color(nsColor: model.overlayColor))
                        .frame(width: 44, height: model.overlayLineWidth)
                        .frame(height: 18)
                    Slider(value: $model.overlayLineWidth, in: 2...16, step: 1)
                        .frame(width: 140)
                    Text("\(Int(model.overlayLineWidth)) pt")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(width: 36, alignment: .trailing)
                }

                Picker("最初のツール", selection: $model.overlayDefaultTool) {
                    ForEach(OverlayTool.allCases) { tool in
                        Text("\(tool.title)（\(tool.shortcutLabel)）").tag(tool)
                    }
                }
            } header: {
                Text("見た目と初期ツール")
            } footer: {
                footnote("プレゼン中に邪魔にならないよう画面上にツールバーは出さず、ここで決めた色と太さで統一します。")
            }

            Section {
                hotKeyRow(
                    title: "起動・再開",
                    combo: $model.overlayHotKey,
                    failed: model.overlayHotKeyFailed
                )
                shortcutGuideRow("フリーハンド / 四角 / 直線", keys: "1 / 2 / 3（または D / R / L）")
                shortcutGuideRow("一時停止（図を残して下の画面を操作）", keys: "Space（または P）")
                shortcutGuideRow("すべて消去 / 1つ戻す", keys: "C または Delete / ⌘Z")
                shortcutGuideRow("終了（図を消して閉じる）", keys: "描き込み中に Esc")
            } header: {
                Text("キーボード操作")
            } footer: {
                footnote("Zoom などで描いた図を相手に見せるには、ウィンドウ単体ではなく「画面全体」または「詳細 > 画面の部分」で共有してください（macOS の仕様上、ウィンドウ単体の共有には別アプリのオーバーレイが写りません）。")
            }
        }
    }

    private func shortcutGuideRow(_ label: String, keys: String) -> some View {
        HStack {
            Text(label)
            Spacer()
            Text(keys)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
        }
    }

    private var recordingPage: some View {
        Form {
            Section("映像") {
                Picker("画質", selection: $model.recordingQuality) {
                    ForEach(RecordingQuality.allCases) { quality in
                        Text(quality.title).tag(quality)
                    }
                }
                caption("\(model.recordingQuality.detail)\n\(model.recordingSizeEstimate)（小さなウィンドウほど少なくなります）")
                Toggle("マウスポインタを写す", isOn: $model.showsCursorInRecording)
                Toggle("開始前に 3 秒カウントダウンする", isOn: $model.recordingCountdown)
            }

            Section {
                Picker("Mac の音", selection: $model.recordingSound) {
                    ForEach(RecordingSoundChoice.allCases) { choice in
                        Text(choice.title(appName: nil)).tag(choice)
                    }
                }
                Picker("マイク", selection: $model.microphone) {
                    MicrophonePickerItems(devices: model.microphones, selection: model.microphone)
                }
            } header: {
                Text("音")
            } footer: {
                footnote("「収録するアプリの音だけ」なら、他のアプリの通知音などは入りません。音・マイク・マウスポインタ・画質は、収録前のバーでもその都度切り替えられます。")
            }
        }
    }

    @State private var showsMeetingServices = false
    @State private var showsEngineInfo = false

    private var meetingPage: some View {
        Form {
            Section {
                Toggle("会議が始まったら収録するか聞く", isOn: $model.detectsMeetings)
                if model.detectsMeetings {
                    DisclosureGroup(isExpanded: $showsMeetingServices) {
                        ForEach(MeetingService.allCases) { service in
                            Toggle(service.title, isOn: model.asksForMeetings(of: service))
                        }
                    } label: {
                        HStack {
                            Text("対象のアプリ")
                            Spacer()
                            Text(MeetingService.allCases.filter { model.asksForMeetings(of: $0).wrappedValue }.map(\.title).joined(separator: "・"))
                                .foregroundStyle(.secondary)
                                .font(.caption)
                        }
                    }
                }
            } header: {
                Text("会議の検出")
            } footer: {
                footnote("会議を見つけると画面の右上で「収録しますか？」と聞き、終わると止めるかも聞きます。")
            }

            Section("文字起こし") {
                Picker("収録後に文字起こし", selection: $model.autoTranscription) {
                    ForEach(AutoTranscription.allCases) { choice in
                        Text(choice.title).tag(choice)
                    }
                }
                Picker("言語", selection: $model.transcriptionLanguage) {
                    ForEach(TranscriptionLanguage.allCases) { language in
                        Text(language.title).tag(language)
                    }
                }
                Toggle("英語の発言に日本語訳をつける（日英併記）", isOn: $model.translatesEnglish)
                if model.translatesEnglish, let reason = TranscriptTranslator.unavailableReason {
                    Label(reason, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Toggle("画面に映った語（名前・用語）を聞き取りのヒントにする", isOn: $model.usesScreenVocabulary)
                Toggle("重要事項と TODO のサマリーを作成する", isOn: $model.summarizesTranscript)
                if model.summarizesTranscript, let reason = TranscriptSummarizer.unavailableReason {
                    Label(reason, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            Section("話者") {
                Toggle("相手の声を話者ごとに分ける", isOn: $model.separatesSpeakers)
                if let reason = SpeakerDiarizer.unavailableReason {
                    Label(reason, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                LabeledContent("自分の名前") {
                    TextField("", text: $model.ownSpeakerName, prompt: Text("自分"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 160)
                }
                VoiceprintList()
            }

            Section {
                LabeledContent("Copilot の URL") {
                    TextField("", text: $model.copilotURL, prompt: Text(Preferences.defaultCopilotURL))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 280)
                }
                LabeledContent("モデル") {
                    TextField("", text: $model.copilotModel, prompt: Text("空欄なら変えない（例: Sonnet）"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 280)
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("プロンプト（会議の記録の前に付ける指示）")
                        Spacer()
                        Button("既定に戻す") { model.consultationPreamble = ConsultationPrompt.defaultPreamble }
                            .controlSize(.small)
                            .disabled(model.consultationPreamble == ConsultationPrompt.defaultPreamble)
                    }
                    TextEditor(text: $model.consultationPreamble)
                        .font(.system(size: 12))
                        .frame(height: 76)
                        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.primary.opacity(0.15)))
                }
                Toggle("収録中にその場で文字起こしする（ショートカットで相談するときに使う）", isOn: $model.liveTranscription)
                if model.liveTranscription, !LiveTranscriber.isSupported {
                    Label("収録中の文字起こしは macOS 26 以降で使えます。", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            } header: {
                Text("会議の相談（Copilot）")
            } footer: {
                footnote("モデルは、Copilot の画面の選択ボタンを押して選びます。画面が変わって選べなかったときは、そのままの選択で入力します。収録中は「収録中の会議について相談」のショートカット（グローバルホットキーで変えられます）、収録後は文字起こしの「相談…」で、会議の内容と質問を Copilot の入力欄に入れます。送信と回答を読むのはご自身で行います。ここに書いた会議の内容は、送信すると Microsoft（会社の Copilot）へ渡ります。")
            }

            Section {
                DisclosureGroup("処理のしくみ", isExpanded: $showsEngineInfo) {
                    caption("文字起こしは \(SpeechEngine.name)、話者分離は \(SpeakerDiarizer.engineName)、サマリーの作成は \(TranscriptSummarizer.engineName)（macOS 26 以降）で、どれも Mac の中だけで処理します。音声や声紋、文字起こしの内容を外へ送ることはありません。")
                    caption("自分の声はマイク、相手の声は Mac の音として別々に録っているので、相手側だけを声紋で聞き分けます。初回は話者分離のモデル（約 280MB）をダウンロードします。")
                    caption("収録前のバーの「文字起こしする」でも切り替えられ、動画エディタの「文字起こし」ボタンからあとで行うこともできます。")
                }
            }
        }
    }

    private var historyPage: some View {
        Form {
            Section {
                Picker("画像", selection: $model.historyRetention) {
                    ForEach(HistoryRetention.allCases) { retention in
                        Text(retention.title).tag(retention)
                    }
                }
                Picker("動画", selection: $model.videoHistoryRetention) {
                    ForEach(HistoryRetention.allCases) { retention in
                        Text(retention.title).tag(retention)
                    }
                }
            } header: {
                Text("保持期間")
            } footer: {
                footnote("期間を過ぎたものは自動でディスクから削除されます。動画を「保存しない」にすると、収録した動画はムービーフォルダの Kiroku に保存されます。")
            }

            Section {
                saveDirectoryRow(title: "画像", kind: .image)
                saveDirectoryRow(title: "動画", kind: .video)
            } header: {
                Text("保存先")
            } footer: {
                footnote("選んだフォルダが見つからないとき（外付けディスクを外したときなど）は、既定の場所に保存します。")
            }
        }
    }

    // MARK: 部品

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func footnote(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// LabeledContent にカスタムビューを渡すと、macOS の Form 上ではラベルと中身が
    /// 縦に積まれてしまい行が 2 段になることがある。HStack で明示的に横並びにする。
    @ViewBuilder
    private func hotKeyRow(title: String, combo: Binding<KeyCombo?>, failed: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                HotKeyRecorder(combo: combo)
                    .frame(width: 170, height: 24)
                    .help("クリックしてからキーを押すと変更できます。Delete で割り当てなし、Esc でキャンセル")
            }
            if failed {
                Label("他の操作や他のアプリが使用中のため登録できませんでした", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    /// 保存先の 1 行。今の場所（短く省略）と、変更・Finder で表示・既定に戻すボタン。
    private func saveDirectoryRow(title: String, kind: HistoryItemKind) -> some View {
        let url = model.saveDirectory(for: kind)
        return HStack(spacing: 6) {
            Text(title)
            Spacer(minLength: 8)
            Text((url.path as NSString).abbreviatingWithTildeInPath)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(url.path)
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } label: {
                Image(systemName: "folder")
            }
            .buttonStyle(.borderless)
            .help("Finder で開く")
            Button("変更…") { model.chooseSaveDirectory(for: kind) }
            if !model.usesDefaultSaveDirectory(for: kind) {
                Button("既定に戻す") { model.resetSaveDirectory(for: kind) }
            }
        }
    }
}

/// システム設定風の、色つきの角丸アイコン。
private struct SettingsIcon: View {
    let pane: SettingsPane
    var size: CGFloat = 22

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
            .fill(pane.tint.gradient)
            .frame(width: size, height: size)
            .overlay(
                Image(systemName: pane.symbolName)
                    .font(.system(size: size * 0.52, weight: .semibold))
                    .foregroundStyle(.white)
            )
    }
}

private struct SidebarRow: View {
    let pane: SettingsPane
    let isSelected: Bool
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                SettingsIcon(pane: pane)
                Text(pane.title)
                    .font(.system(size: 13))
                    .foregroundStyle(isSelected ? Color.white : Color.primary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isSelected ? Color.accentColor : (isHovering ? Color.primary.opacity(0.06) : Color.clear))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }
}

private struct SidebarMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

/// 覚えている声紋の数と、声紋の一覧を開くボタン。
private struct VoiceprintList: View {

    @ObservedObject private var store = VoiceprintStore.shared

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("覚えている声紋")
                Text(store.voiceprints.isEmpty
                     ? "まだありません。文字起こしで相手に名前をつけると加わります。"
                     : store.voiceprints.map(\.name).joined(separator: "、"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer()
            Button("声紋を管理…") { VoiceprintsWindowController.show() }
        }
    }
}

@MainActor
final class SettingsWindowController: NSWindowController {

    private static var shared: SettingsWindowController?

    static func show(pane: SettingsPane? = nil) {
        if let existing = shared, pane == nil {
            NSApp.activate(ignoringOtherApps: true)
            existing.window?.makeKeyAndOrderFront(nil)
            return
        }
        shared?.close()

        let controller = SettingsWindowController(pane: pane ?? .general)
        shared = controller

        NSApp.activate(ignoringOtherApps: true)
        controller.showWindow(nil)
        controller.window?.center()
        controller.window?.makeKeyAndOrderFront(nil)
    }

    private init(pane: SettingsPane) {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 720, height: 540),
            styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Kiroku 設定"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false

        super.init(window: window)
        // 閉じたら作り直す。収録前のバーなど、他の場所で変えた設定を次に開いたとき読み直すため。
        window.delegate = self

        let hosting = NSHostingView(rootView: SettingsView(model: SettingsModel(), pane: pane))
        window.contentView = hosting
        window.setContentSize(CGSize(width: 720, height: 540))
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

}

extension SettingsWindowController: NSWindowDelegate {

    func windowWillClose(_ notification: Notification) {
        Self.shared = nil
    }
}
