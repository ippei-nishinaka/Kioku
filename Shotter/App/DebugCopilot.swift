#if DEBUG
import AppKit
import WebKit

/// Issue #23 の試作。`--debug-copilot [URL]` で Microsoft 365 Copilot を WKWebView で開き、
/// 会社のテナントで WKWebView からログインできるか（条件付きアクセスで弾かれないか）と、
/// 入力欄へ文章を自動で入れられるかを確かめる。
///
/// ログインの状態（Cookie）は既定のデータストアに残るので、2 回目以降はログインし直さなくてよい。
/// 遷移・失敗・JavaScript の結果は画面下の欄と DebugSupport.log に出す。
extension DebugSupport {

    @MainActor
    static func openCopilotSpike() {
        let defaultURL = "https://m365.cloud.microsoft/chat"
        var urlString = defaultURL
        if let index = CommandLine.arguments.firstIndex(of: "--debug-copilot"),
           CommandLine.arguments.indices.contains(index + 1),
           !CommandLine.arguments[index + 1].hasPrefix("-") {
            urlString = CommandLine.arguments[index + 1]
        }
        let controller = CopilotSpikeWindowController(url: URL(string: urlString) ?? URL(string: defaultURL)!)
        CopilotSpikeWindowController.current = controller
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

@MainActor
private final class CopilotSpikeWindowController: NSWindowController, WKNavigationDelegate, WKUIDelegate {

    static var current: CopilotSpikeWindowController?

    private let webView: WKWebView
    private let addressField = NSTextField()
    private let promptField = NSTextField()
    private let logView = NSTextView()
    private let startURL: URL

    private static let samplePrompt = """
    以下は今の会議の発言です。これまでの経緯を踏まえて、次に確認すべきことを 3 つ挙げてください。
    自分: 来週のリリースはこのまま進めて大丈夫そうですか。
    相手A: テストはほぼ終わっていますが、移行手順のレビューがまだです。
    """

    init(url: URL) {
        startURL = url

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        // Microsoft のログイン画面が「対応していないブラウザ」と判定しないよう、Safari と名乗る。
        configuration.applicationNameForUserAgent = "Version/26.0 Safari/605.1.15"
        webView = WKWebView(frame: .zero, configuration: configuration)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1100, height: 820),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Copilot 試作（WKWebView）"
        window.center()
        super.init(window: window)

        webView.navigationDelegate = self
        webView.uiDelegate = self
        buildLayout(in: window)
        log("開く: \(url.absoluteString)")
        webView.load(URLRequest(url: url))
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: - レイアウト

    private func buildLayout(in window: NSWindow) {
        addressField.isEditable = false
        addressField.isSelectable = true
        addressField.lineBreakMode = .byTruncatingMiddle
        addressField.font = .monospacedSystemFont(ofSize: 11, weight: .regular)

        promptField.stringValue = Self.samplePrompt.replacingOccurrences(of: "\n", with: " / ")
        promptField.placeholderString = "入力欄に入れる文章"

        let buttons = NSStackView(views: [
            button("戻る", #selector(goBack)),
            button("再読み込み", #selector(reload)),
            button("最初の URL", #selector(goHome)),
            button("入力欄に入れる", #selector(fillPrompt)),
            button("入れて送信", #selector(fillAndSend)),
            button("ページを調べる", #selector(inspectPage)),
            button("ログを消す", #selector(clearLog)),
        ])
        buttons.spacing = 6

        logView.isEditable = false
        logView.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        let logScroll = NSScrollView()
        logScroll.documentView = logView
        logScroll.hasVerticalScroller = true
        logView.autoresizingMask = [.width]
        logScroll.heightAnchor.constraint(equalToConstant: 150).isActive = true

        let stack = NSStackView(views: [addressField, buttons, promptField, webView, logScroll])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        for view in [addressField, promptField, webView, logScroll] {
            view.translatesAutoresizingMaskIntoConstraints = false
            view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -16).isActive = true
        }
        // ログイン画面の URL はとても長い。文字の幅でウィンドウが横に広がらないよう、欄は切り詰めて表示する。
        for field in [addressField, promptField] {
            field.cell?.usesSingleLineMode = true
            field.cell?.truncatesLastVisibleLine = true
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        webView.setContentHuggingPriority(.defaultLow, for: .vertical)
        window.contentView = stack
    }

    private func button(_ title: String, _ action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .rounded
        return button
    }

    // MARK: - 操作

    @objc private func goBack() { webView.goBack() }
    @objc private func reload() { webView.reload() }
    @objc private func goHome() { webView.load(URLRequest(url: startURL)) }
    @objc private func clearLog() { logView.string = "" }

    @objc private func fillPrompt() { runFill(send: false) }
    @objc private func fillAndSend() { runFill(send: true) }

    /// 入力欄（textarea / contenteditable / role=textbox）を探して文章を入れる。
    /// React などの画面でも値が反映されるよう、execCommand("insertText") で打ち込んだのと同じ扱いにする。
    private func runFill(send: Bool) {
        let text = promptField.stringValue.replacingOccurrences(of: " / ", with: "\n")
        let script = """
        (() => {
          const candidates = [
            ...document.querySelectorAll('textarea'),
            ...document.querySelectorAll('[contenteditable="true"]'),
            ...document.querySelectorAll('[role="textbox"]'),
          ].filter(el => el.offsetParent !== null);
          if (candidates.length === 0) return 'NG: 入力欄が見つからない';
          const el = candidates[0];
          el.focus();
          if (el.tagName === 'TEXTAREA') { el.select(); } else { document.execCommand('selectAll', false); }
          const ok = document.execCommand('insertText', false, text);
          let sent = 'not-sent';
          if (send) {
            const buttons = [...document.querySelectorAll('button')].filter(b => !b.disabled && b.offsetParent !== null);
            const sendButton = buttons.find(b => /送信|Send|Submit/i.test((b.getAttribute('aria-label') || '') + ' ' + (b.title || '') + ' ' + b.textContent));
            if (sendButton) { sendButton.click(); sent = 'clicked: ' + (sendButton.getAttribute('aria-label') || sendButton.textContent.trim()); }
            else { sent = 'NG: 送信ボタンが見つからない'; }
          }
          return 'OK: ' + el.tagName.toLowerCase()
            + (el.getAttribute('aria-label') ? ' [' + el.getAttribute('aria-label') + ']' : '')
            + ' 候補' + candidates.length + '件 insertText=' + ok + ' ' + sent;
        })()
        """
        evaluate(script, arguments: ["text": text, "send": send], label: send ? "入れて送信" : "入力欄に入れる")
    }

    /// ログイン後の画面にどんな入力欄・ボタンがあるかを書き出す（入力欄を探す処理を決めるため）。
    @objc private func inspectPage() {
        let script = """
        (() => {
          const visible = el => el.offsetParent !== null;
          const describe = el => el.tagName.toLowerCase()
            + (el.id ? '#' + el.id : '')
            + (el.getAttribute('aria-label') ? ' [' + el.getAttribute('aria-label') + ']' : '')
            + (el.getAttribute('placeholder') ? ' placeholder=' + el.getAttribute('placeholder') : '');
          const inputs = [...document.querySelectorAll('textarea, [contenteditable="true"], [role="textbox"], input[type="text"]')].filter(visible).map(describe);
          const buttons = [...document.querySelectorAll('button[aria-label]')].filter(visible).map(b => b.getAttribute('aria-label')).slice(0, 30);
          const iframes = [...document.querySelectorAll('iframe')].map(f => f.src).slice(0, 10);
          return 'title=' + document.title + '\\n入力欄: ' + JSON.stringify(inputs) + '\\nボタン: ' + JSON.stringify(buttons) + '\\niframe: ' + JSON.stringify(iframes);
        })()
        """
        evaluate(script, arguments: [:], label: "ページを調べる")
    }

    private func evaluate(_ body: String, arguments: [String: Any], label: String) {
        // callAsyncJavaScript は本文を関数として包むので、即時関数の結果を return する。
        webView.callAsyncJavaScript("return " + body, arguments: arguments, in: nil, in: .page) { [weak self] result in
            switch result {
            case .success(let value): self?.log("\(label): \(String(describing: value))")
            case .failure(let error): self?.log("\(label) 失敗: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        log("→ \(webView.url?.host ?? "?") \(webView.url?.path ?? "")")
        addressField.stringValue = webView.url?.absoluteString ?? ""
    }

    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        log("  リダイレクト → \(webView.url?.host ?? "?") \(webView.url?.path ?? "")")
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        addressField.stringValue = webView.url?.absoluteString ?? ""
        log("✓ 読み込み完了: \(webView.title ?? "") (\(webView.url?.host ?? "?"))")
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        log("✗ 失敗: \(error.localizedDescription)")
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        log("✗ 開けない: \(error.localizedDescription)")
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        if let http = navigationResponse.response as? HTTPURLResponse, http.statusCode >= 400, navigationResponse.isForMainFrame {
            log("  HTTP \(http.statusCode): \(http.url?.absoluteString ?? "")")
        }
        decisionHandler(.allow)
    }

    // MARK: - WKUIDelegate

    /// ログインがポップアップ（window.open）で開く場合も、同じ画面で開いて流れを止めない。
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        log("  ポップアップ → 同じ画面で開く: \(navigationAction.request.url?.absoluteString ?? "")")
        webView.load(navigationAction.request)
        return nil
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping () -> Void
    ) {
        log("alert: \(message)")
        completionHandler()
    }

    // MARK: - ログ

    private func log(_ message: String) {
        DebugSupport.log("[copilot] " + message)
        logView.string += message + "\n"
        logView.scrollToEndOfDocument(nil)
    }
}
#endif
