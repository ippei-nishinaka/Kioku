import AppKit
import Combine
import SwiftUI
import WebKit

/// 会議の内容について Copilot に相談するウィンドウ。動画ごとに 1 つと、収録中用に 1 つ。
/// 上で質問を書くと、会議の記録と合わせた文章を作り、下の Copilot の入力欄に入れる（送信はご自身で）。
/// 収録中は、左に収録後と同じ文字起こしの画面、右に相談、の 2 ペインにする。
@MainActor
final class ConsultationWindowController: NSWindowController, NSWindowDelegate {

    private enum Key: Hashable {
        case video(URL)
        case live
    }

    private static var controllers: [Key: ConsultationWindowController] = [:]

    private let key: Key
    /// 中の Copilot。デバッグの確認用に外から触れるようにしている。
    let web: CopilotWebController

    @discardableResult
    static func show(model: TranscriptViewModel) -> ConsultationWindowController {
        present(.video(model.videoURL.standardizedFileURL)) {
            ConsultationWindowController(model: model, key: .video(model.videoURL.standardizedFileURL), subtitle: model.videoURL.lastPathComponent)
        }
    }

    /// 収録中のショートカットから開く。収録中でなければ、使えないことを伝える。
    static func showForRecording() {
        guard RecordingCoordinator.shared.isRecording else {
            HUDPresenter.show("収録中に使えます（収録後は文字起こしの「相談…」から）", symbolName: "record.circle")
            return
        }
        present(.live) {
            ConsultationWindowController(model: TranscriptViewModel(live: .shared), key: .live, subtitle: "収録中")
        }
    }

    @discardableResult
    private static func present(_ key: Key, make: () -> ConsultationWindowController) -> ConsultationWindowController {
        let controller = controllers[key] ?? make()
        controllers[key] = controller
        // 開いている間は Dock にアイコンを出して、ウィンドウを切り替えやすくする。
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        return controller
    }

    private init(model: TranscriptViewModel, key: Key, subtitle: String) {
        self.key = key
        let web = CopilotWebController(url: Preferences.copilotWebURL)
        self.web = web
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 820, height: 860),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "会議について相談"
        window.subtitle = subtitle
        window.isReleasedWhenClosed = false
        if model.isLive {
            window.contentView = NSHostingView(rootView: HSplitView {
                TranscriptView(model: model)
                    .frame(minWidth: 380, idealWidth: 460)
                ConsultationView(model: model, web: web)
                    .frame(minWidth: 520, idealWidth: 760)
            })
            window.setContentSize(CGSize(width: 1240, height: 860))
        } else {
            window.contentView = NSHostingView(rootView: ConsultationView(model: model, web: web))
            window.setContentSize(CGSize(width: 820, height: 860))
        }
        window.center()
        super.init(window: window)
        window.delegate = self
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func windowWillClose(_ notification: Notification) {
        web.shutdown()
        Self.controllers[key] = nil
        if Self.controllers.isEmpty { NSApp.setActivationPolicy(.accessory) }
    }
}

private struct ConsultationView: View {

    @ObservedObject var model: TranscriptViewModel
    @ObservedObject var web: CopilotWebController
    @ObservedObject private var live = LiveTranscriber.shared

    @State private var question = ""
    @State private var recentOnly = false
    @State private var status: Status?
    @FocusState private var isQuestionFocused: Bool
    /// 入力欄に入れるのを待っている間（Copilot の画面の準備が終わるまで、最長 15 秒）。
    @State private var isFilling = false

    private struct Status {
        let text: String
        let isError: Bool
    }

    private var prompt: String {
        guard let transcript = model.transcript else { return "" }
        return ConsultationPrompt.build(
            transcript: transcript,
            title: model.title,
            question: question,
            preamble: Preferences.consultationPreamble,
            recentOnly: recentOnly
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            composer
            Divider()
            copilotPane
        }
        .frame(minWidth: 560, minHeight: 520)
        .onAppear {
            DispatchQueue.main.async { isQuestionFocused = true }
        }
        .onChange(of: web.isLoading) { isLoading in
            guard !isLoading else { return }
            // Copilot は読み込みのあとしばらくしてから自分の入力欄にフォーカスを取る。
            // ユーザーが Copilot の画面をクリックするまでは、取られるたびに質問欄へ戻す。
            Task {
                for delay in [0.1, 0.5, 0.9, 1.5, 2.0] {
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    returnFocusToQuestion()
                }
            }
        }
    }

    // MARK: 質問と文章

    private var composer: some View {
        let text = prompt
        let characterCount = text.count
        let isLong = characterCount > ConsultationPrompt.longPromptCharacterCount
        return VStack(alignment: .leading, spacing: 8) {
            if model.isLive { liveStatus }
            Text("質問").font(.system(size: 12, weight: .semibold))
            TextEditor(text: $question)
                .font(.system(size: 13))
                .focused($isQuestionFocused)
                .frame(height: 64)
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.primary.opacity(0.18)))

            HStack(spacing: 10) {
                Toggle("発言は直近だけ（約 \(ConsultationPrompt.recentCharacterBudget.formatted()) 字）", isOn: $recentOnly)
                    .font(.system(size: 11))
                Spacer(minLength: 0)
                Text("\(characterCount.formatted()) 字")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(isLong ? .orange : .secondary)
            }
            if isLong {
                Label("長いと Copilot が受け付けないことがあります。「発言は直近だけ」にすると短くなります。", systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
            }

            HStack(spacing: 8) {
                Button {
                    Task { await fill(prompt) }
                } label: {
                    Label("Copilot の入力欄に入れる", systemImage: "text.insert")
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.transcript == nil || isFilling)
                .help("会議の記録と質問を、下の Copilot の入力欄に入れます。送信はご自身で押してください。")

                Button {
                    Pasteboard.copy(text: prompt)
                    NSWorkspace.shared.open(Preferences.copilotWebURL)
                    status = Status(text: "クリップボードにコピーして、ブラウザで Copilot を開きました。貼り付けてください。", isError: false)
                } label: {
                    Label("コピーしてブラウザで開く", systemImage: "doc.on.doc")
                }
                .disabled(model.transcript == nil)
                .help("下の画面を使わず、いつものブラウザの Copilot に貼り付けたいとき")

                if isFilling {
                    ProgressView().controlSize(.small)
                    Text("Copilot の入力欄を待っています…")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                } else if let status {
                    Text(status.text)
                        .font(.system(size: 11))
                        .foregroundStyle(status.isError ? Color.orange : Color.secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 0)
            }
        }
        .padding(12)
    }

    private func returnFocusToQuestion() {
        guard !web.userHasClickedWeb, web.webViewHasFocus else { return }
        isQuestionFocused = false
        DispatchQueue.main.async { isQuestionFocused = true }
    }

    /// 収録中の文字起こしの状態。
    @ViewBuilder
    private var liveStatus: some View {
        let count = model.transcript?.segments.count ?? 0
        if let failure = live.failure {
            Label(failure, systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 11)).foregroundStyle(.orange)
        } else if let note = live.separationNote {
            Label(note, systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 11)).foregroundStyle(.orange)
        } else if !LiveTranscriber.isSupported {
            Label("収録中の文字起こしは macOS 26 以降で使えます。質問だけを入れます。", systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 11)).foregroundStyle(.orange)
        } else if !live.isActive && !RecordingCoordinator.shared.isRecording {
            Label("収録は終わりました。ここまでの発言 \(count) 件で相談できます。", systemImage: "waveform")
                .font(.system(size: 11)).foregroundStyle(.secondary)
        } else {
            Label(count == 0 ? "収録中の発言を文字起こししています（まだ聞き取れていません）" : "収録中の発言 \(count) 件を文字起こし中。押した時点までの内容が入ります（左の画面で名前も変えられます）。", systemImage: "waveform")
                .font(.system(size: 11)).foregroundStyle(.secondary)
        }
    }

    private func fill(_ text: String) async {
        isFilling = true
        status = nil
        let result = await web.fill(text)
        isFilling = false
        switch result {
        case .filled:
            status = Status(
                text: "入力欄に入れました。内容を確かめて、送信してください。" + (web.modelNote.map { "\n" + $0 } ?? ""),
                isError: web.modelNote != nil
            )
        case .failed(let reason):
            // 入力欄に入れられないときは、クリップボードへ回す。
            Pasteboard.copy(text: text)
            status = Status(text: "\(reason)。クリップボードにコピーしたので、Copilot に貼り付けてください。", isError: true)
        }
    }

    // MARK: Copilot

    private var copilotPane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button { web.reload() } label: { Image(systemName: "arrow.clockwise") }
                    .help("再読み込み")
                Button { web.goHome() } label: { Image(systemName: "house") }
                    .help("Copilot の最初のページへ")
                Text(web.host)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if web.isLoading { ProgressView().controlSize(.small) }
                if let error = web.loadError {
                    Text(error).font(.system(size: 11)).foregroundStyle(.orange).lineLimit(1)
                }
                Spacer(minLength: 0)
                Text("ログインは Copilot の画面で行います")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            Divider()
            CopilotWebViewHost(webView: web.webView)
        }
    }
}

private struct CopilotWebViewHost: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}
