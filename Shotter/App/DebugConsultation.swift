#if DEBUG
import AppKit
import WebKit

/// `--debug-consultation <出力先フォルダ>`：作り物の文字起こしで「相談」ウィンドウを開き、
/// Copilot の入力欄に文章を入れて（送信はしない）、入った内容と画面を書き出す。
/// ログインが済んでいること（`--debug-copilot` で一度ログインしておく）が前提。
extension DebugSupport {

    @MainActor
    static func runConsultationCheck() {
        guard let index = CommandLine.arguments.firstIndex(of: "--debug-consultation"),
              CommandLine.arguments.indices.contains(index + 1) else {
            log("[consult] 使い方: --debug-consultation <出力先フォルダ>")
            return
        }
        let folder = URL(fileURLWithPath: CommandLine.arguments[index + 1])
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        Task { @MainActor in
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Shotter-DebugConsult-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let videoURL = dir.appendingPathComponent("261217100000 週次プロダクト定例.mov")
            try? Data().write(to: videoURL)

            let transcript = Transcript(
                speakers: [
                    .init(key: "me", name: "自分", isMe: true),
                    .init(key: "a", name: "田中", isMe: false),
                ],
                segments: [
                    .init(start: 4, end: 16, speakerKey: "me", text: "来週のリリースはこのまま進めて大丈夫そうですか。"),
                    .init(start: 18, end: 30, speakerKey: "a", text: "テストはほぼ終わっていますが、移行手順のレビューがまだです。"),
                ],
                language: "ja-JP", engine: "debug", createdAt: Date(), notes: [],
                summary: .init(keyPoints: ["リリースは来週の予定"], todos: ["移行手順のレビューを終わらせる"])
            )
            HistoryStore.shared.saveTranscript(transcript, for: videoURL)

            let model = TranscriptViewModel(videoURL: videoURL)
            let controller = ConsultationWindowController.show(model: model)
            let web = controller.web

            // 読み込みと、ログイン済みなら入力欄が出るまで待つ（最長 40 秒）。
            var waited = 0.0
            while waited < 40 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                waited += 1
                let ready = try? await web.webView.callAsyncJavaScript(
                    "return [...document.querySelectorAll('textarea,[contenteditable=\"true\"],[role=\"textbox\"]')].some(e => e.offsetParent !== null)",
                    arguments: [:], in: nil, contentWorld: .page) as? Bool
                if ready == true { break }
            }
            log("[consult] host=\(web.host) 待ち=\(Int(waited))秒")

            let prompt = ConsultationPrompt.build(
                transcript: transcript, title: model.title, question: "次に確認すべきことを 3 つ挙げてください。",
                preamble: Preferences.consultationPreamble, recentOnly: false)
            let result = await web.fill(prompt)
            log("[consult] fill=\(result)")
            try? await Task.sleep(nanoseconds: 1_000_000_000)

            // 入力欄に入った中身と、送信されていないこと（回答の欄が無いこと）を確かめる。
            let readback = try? await web.webView.callAsyncJavaScript("""
                const el = [...document.querySelectorAll('textarea,[contenteditable="true"],[role="textbox"]')].find(e => e.offsetParent !== null);
                return el ? (el.value ?? el.innerText) : null
                """, arguments: [:], in: nil, contentWorld: .page) as? String
            log("[consult] 入力欄の文字数=\(readback?.count ?? -1) 一致=\(readback?.replacingOccurrences(of: "\\s", with: "", options: .regularExpression) == prompt.replacingOccurrences(of: "\\s", with: "", options: .regularExpression))")
            log("[consult] 入力欄の先頭: \((readback ?? "").prefix(80).replacingOccurrences(of: "\n", with: " / "))")

            writePNG(of: controller.window, to: folder.appendingPathComponent("consultation-window.png"))
            web.webView.takeSnapshot(with: nil) { image, _ in
                if let tiff = image?.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
                   let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: folder.appendingPathComponent("consultation-copilot.png"))
                }
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            NSApp.terminate(nil)
        }
    }
}
#endif
