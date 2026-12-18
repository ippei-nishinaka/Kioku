import AppKit
import WebKit

/// 相談パネルの中で Microsoft 365 Copilot を表示する WKWebView。
///
/// 送信と回答を読むのはユーザー本人。ここでは入力欄に文章を入れるところまでしかしない
/// （画面を出さない操作・内部 API の呼び出しはしない）。
/// ログインの状態は既定のデータストアに残るので、2 回目からは入り直さなくてよい。
@MainActor
final class CopilotWebController: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {

    enum FillResult: Equatable {
        case filled
        case failed(String)
    }

    let webView: WKWebView
    private let startURL: URL

    @Published private(set) var isLoading = false
    @Published private(set) var host = ""
    @Published private(set) var loadError: String?
    /// ユーザーが Copilot の画面を自分でクリックしたか。クリックするまでは、Copilot が勝手に取った入力欄のフォーカスを返してよい。
    private(set) var userHasClickedWeb = false
    /// 選んでおくモデルを選べなかったときの知らせ（入力は続けている）。
    @Published private(set) var modelNote: String?
    private var modelAttempted = false
    private var clickMonitor: Any?

    /// Copilot の画面の中（ページの入力欄など）にキー入力が向いているか。
    var webViewHasFocus: Bool {
        guard let responder = webView.window?.firstResponder as? NSView else { return false }
        return responder === webView || responder.isDescendant(of: webView)
    }

    init(url: URL) {
        startURL = url
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        // Microsoft のログイン画面が「対応していないブラウザ」と判定しないよう、Safari と名乗る。
        configuration.applicationNameForUserAgent = "Version/26.0 Safari/605.1.15"
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.load(URLRequest(url: url))

        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            if let self, let window = self.webView.window, event.window === window {
                let point = self.webView.convert(event.locationInWindow, from: nil)
                if self.webView.bounds.contains(point) { self.userHasClickedWeb = true }
            }
            return event
        }
    }

    /// ウィンドウを閉じるときに呼ぶ。
    func shutdown() {
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        clickMonitor = nil
    }

    func reload() {
        loadError = nil
        if webView.url == nil { webView.load(URLRequest(url: startURL)) } else { webView.reload() }
    }

    func goHome() {
        loadError = nil
        webView.load(URLRequest(url: startURL))
    }

    /// 入力欄（textarea / contenteditable / role=textbox）を探して文章を入れる。送信はしない。
    /// 開いた直後は、ページの読み込みや画面の準備が終わっておらず、入力欄が無い・入れても消えることがある。
    /// そのため、入力欄に入ったことを確かめながら、最長 15 秒まで待ってやり直す。
    /// ログインの画面が出ているときは、待たずに知らせる。
    func fill(_ text: String) async -> FillResult {
        let deadline = Date().addingTimeInterval(15)
        var lastReason = "入力欄が見つかりません"
        while true {
            if isOnSignInPage {
                return .failed("Copilot にログインしてから、もう一度押してください")
            }
            if !isLoading {
                await selectModelOnce()
                switch await tryFill(text) {
                case .filled: return .filled
                case .failed(let reason): lastReason = reason
                }
            }
            if Date() >= deadline { return .failed(lastReason) }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
    }

    // MARK: - モデルの選択（うまくいかなくても入力は続ける）

    private enum ModelStep { case already, opened, notFound, picked, failed }

    /// Copilot の画面で、設定したモデル（既定は Sonnet）を選ぶ。1 つの画面につき一度だけ。
    /// 選択ボタンが見つからない、押しても選べない、などのときは何もせず、いまの選択のまま進める。
    private func selectModelOnce() async {
        let model = Preferences.copilotModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !modelAttempted, !model.isEmpty else { return }

        // 選択ボタンがまだ出ていないだけなら、次の周回でやり直す。
        switch await runModelStep(.open, model: model) {
        case .notFound: return
        case .already:  modelAttempted = true; modelNote = nil; return
        default: break
        }
        modelAttempted = true

        try? await Task.sleep(nanoseconds: 400_000_000)
        let family = ["claude": "Claude", "sonnet": "Claude", "opus": "Claude", "haiku": "Claude", "gpt": "GPT"]
            .first { model.lowercased().contains($0.key) }?.value
        if let family {
            _ = await runModelStep(.family(family), model: model)
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
        let picked = await runModelStep(.pick, model: model)
        try? await Task.sleep(nanoseconds: 500_000_000)
        let verified = await runModelStep(.verify, model: model)

        if picked == .picked, verified == .already {
            modelNote = nil
        } else {
            await closeMenus()
            modelNote = "モデルは「\(model)」を選べませんでした（いまの選択のまま入力しました）"
        }
    }

    private enum ModelAction {
        case open, family(String), pick, verify
    }

    /// 開いたままのメニューを Esc で閉じる。
    private func closeMenus() async {
        let script = """
        for (const t of [document.activeElement, document.body, document]) {
          if (t) t.dispatchEvent(new KeyboardEvent('keydown', {key: 'Escape', code: 'Escape', keyCode: 27, bubbles: true}));
        }
        """
        _ = try? await webView.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .page)
    }

    private func runModelStep(_ action: ModelAction, model: String) async -> ModelStep {
        let common = """
        const vis = e => e.getClientRects().length > 0;
        const label = e => ((e.innerText || '') + ' ' + (e.getAttribute('aria-label') || '')).trim();
        const re = new RegExp(model.replace(/[.*+?^${}()|[\\]\\\\]/g, '\\\\$&'), 'i');
        const headerButtons = () => [...document.querySelectorAll('button,[role="button"],[role="combobox"]')]
          .filter(vis).filter(b => b.getBoundingClientRect().top < 160);
        const items = () => [...document.querySelectorAll('[role^="menuitem"],[role="option"],[role="menu"] button,[role="listbox"] *')].filter(vis);
        const fire = el => { for (const t of ['pointerover','mouseover','pointerenter','mouseenter']) el.dispatchEvent(new MouseEvent(t, {bubbles: true})); el.click(); };
        """
        let body: String
        var arguments: [String: Any] = ["model": model]
        switch action {
        case .open:
            body = """
            if (headerButtons().some(b => re.test(label(b)))) return 'already';
            const trigger = headerButtons().find(b => /^(自動|Auto|Smart|GPT|Claude|Sonnet|Opus|Quick|Think)/i.test(label(b)));
            if (!trigger) return 'notFound';
            trigger.click();
            return 'opened';
            """
        case .family(let family):
            arguments["family"] = family
            body = """
            const target = items().find(e => label(e).startsWith(family));
            if (!target) return 'notFound';
            fire(target);
            return 'opened';
            """
        case .pick:
            body = """
            const target = items().filter(e => re.test(label(e))).sort((a, b) => label(a).length - label(b).length)[0];
            if (!target) return 'failed';
            fire(target);
            return 'picked';
            """
        case .verify:
            body = "return headerButtons().some(b => re.test(label(b))) ? 'already' : 'failed';"
        }
        do {
            let value = try await webView.callAsyncJavaScript(common + body, arguments: arguments, in: nil, contentWorld: .page)
            switch value as? String {
            case "already":  return .already
            case "opened":   return .opened
            case "notFound": return .notFound
            case "picked":   return .picked
            default:         return .failed
            }
        } catch {
            return .failed
        }
    }

    private var isOnSignInPage: Bool {
        host.contains("login.microsoftonline.com") || host.contains("okta.com") || host.contains("login.live.com")
    }

    private func tryFill(_ text: String) async -> FillResult {
        let script = """
        const candidates = [
          ...document.querySelectorAll('textarea'),
          ...document.querySelectorAll('[contenteditable="true"]'),
          ...document.querySelectorAll('[role="textbox"]'),
        ].filter(el => el.offsetParent !== null);
        if (candidates.length === 0) return '入力欄が見つかりません';
        const label = el => (el.getAttribute('aria-label') || el.getAttribute('placeholder') || '');
        const el = candidates.find(el => /メッセージ|message|ask|chat/i.test(label(el))) || candidates[0];
        el.focus();
        if (el.tagName === 'TEXTAREA') { el.select(); } else { document.execCommand('selectAll', false); }
        const ok = document.execCommand('insertText', false, text);
        const value = (el.value !== undefined ? el.value : el.innerText) || '';
        // 入ったように見えても、画面の準備前だと消えることがあるので、中身が残っているかまで確かめる。
        if (!ok || value.trim().length === 0) return '入力欄に文章を入れられませんでした';
        return 'OK';
        """
        do {
            let value = try await webView.callAsyncJavaScript(script, arguments: ["text": text], in: nil, contentWorld: .page)
            let message = (value as? String) ?? ""
            return message == "OK" ? .filled : .failed(message)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        isLoading = true
        host = webView.url?.host ?? host
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoading = false
        loadError = nil
        host = webView.url?.host ?? ""
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        isLoading = false
        loadError = error.localizedDescription
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        isLoading = false
        // 別のページへの遷移に切り替わっただけ（-999）のときは出さない。
        if (error as NSError).code == NSURLErrorCancelled { return }
        loadError = error.localizedDescription
    }

    // MARK: - WKUIDelegate

    /// ログインがポップアップ（window.open）で開く場合も、同じ画面で開いて流れを止めない。
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        webView.load(navigationAction.request)
        return nil
    }
}
