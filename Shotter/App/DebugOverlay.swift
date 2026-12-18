#if DEBUG
import AppKit

extension DebugSupport {

    /// `--debug-overlay <フォルダ>` で、画面への描き込みオーバーレイの動きと設定画面を検証し、PNG と結果レポートを書き出して終了する。
    @MainActor
    static func checkOverlayAndQuit() {
        guard let flagIndex = CommandLine.arguments.firstIndex(of: "--debug-overlay"),
              CommandLine.arguments.indices.contains(flagIndex + 1)
        else {
            log("使い方: --debug-overlay <出力フォルダ>")
            exit(1)
        }

        let outputDir = URL(fileURLWithPath: CommandLine.arguments[flagIndex + 1], isDirectory: true)
        try? FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

        Task { @MainActor in
            var failures: [String] = []
            func check(_ condition: Bool, _ message: String) {
                if condition {
                    log("  ✓ \(message)")
                } else {
                    log("  ✗ \(message)")
                    failures.append(message)
                }
            }

            let savedEditorLineWidth = Preferences.lineWidth
            let savedOverlayColor = Preferences.overlayColor
            let savedOverlayWidth = Preferences.overlayLineWidth
            let savedDefaultTool = Preferences.overlayDefaultTool
            defer {
                Preferences.lineWidth = savedEditorLineWidth
                Preferences.overlayColor = savedOverlayColor
                Preferences.overlayLineWidth = savedOverlayWidth
                Preferences.overlayDefaultTool = savedDefaultTool
            }

            Preferences.overlayColor = .systemRed
            Preferences.overlayLineWidth = 5
            Preferences.overlayDefaultTool = .freehand

            let coordinator = OverlayCoordinator.shared
            coordinator.activateOrResume(showsHUD: false)
            try? await Task.sleep(nanoseconds: 250_000_000)

            guard let store = coordinator.store,
                  let canvasPanel = coordinator.canvasPanel
            else {
                log("✗ オーバーレイを開けませんでした")
                exit(1)
            }

            let canvas = canvasPanel.canvasView
            let visibleOwnPanels = NSApp.windows.filter { $0.isVisible && $0 is NSPanel }
            check(coordinator.isActive, "オーバーレイが有効になった")
            check(!coordinator.isClickThrough, "初期状態は描き込みモード")
            check(coordinator.currentTool == .freehand && store.tool == .freehand, "初期ツールはフリーハンド")
            check(visibleOwnPanels.count == 1 && visibleOwnPanels.first === canvasPanel, "画面上にツールバーを出さず透明キャンバス 1 枚だけが表示されている")
            check(!canvasPanel.ignoresMouseEvents, "描き込み中はキャンバスがマウス入力を受け取る")
            check(canvasPanel.sharingType != .none, "キャンバスは画面共有に写る設定（sharingType=\(canvasPanel.sharingType.rawValue)）")
            check(canvas.imageRect == canvas.bounds && !canvas.bounds.isEmpty, "キャンバスが余白なしで画面全体を覆っている（\(canvas.bounds.size)）")
            check(Preferences.lineWidth == savedEditorLineWidth, "静止画エディタの線幅設定を上書きしていない")

            // 3 ツールのキー割り当て（1/2/3 と D/O/L）を確かめる。
            check(OverlayTool.matching(character: "1") == .freehand && OverlayTool.matching(character: "d") == .freehand, "1 / D でフリーハンドを選べる")
            check(OverlayTool.matching(character: "2") == .rectangle && OverlayTool.matching(character: "r") == .rectangle, "2 / R で四角を選べる")
            check(OverlayTool.matching(character: "3") == .line && OverlayTool.matching(character: "l") == .line, "3 / L で直線を選べる")

            coordinator.selectTool(.rectangle, showsHUD: false)
            check(coordinator.currentTool == .rectangle && store.tool == .rectangle, "四角へ切り替わった")
            coordinator.selectTool(.line, showsHUD: false)
            check(coordinator.currentTool == .line && store.tool == .line, "直線へ切り替わった")
            coordinator.selectTool(.freehand, showsHUD: false)

            // 3 種類（フリーハンド・四角・直線）だけを設定色・設定太さで描く。
            let scale = store.pixelScale
            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: x * scale, y: y * scale)
            }
            let style = store.currentStyle

            store.add(RectangleAnnotation(start: pt(112, 200), end: pt(490, 325), style: style))
            store.add(LineAnnotation(start: pt(130, 165), end: pt(485, 165), style: style))
            store.add(FreehandAnnotation(
                points: [
                    pt(530, 260), pt(505, 258), pt(495, 262),
                    pt(510, 245), pt(495, 262), pt(512, 276),
                ],
                style: style
            ))
            store.add(FreehandAnnotation(
                points: [pt(530, 260), pt(575, 254), pt(620, 260), pt(660, 252)],
                style: style
            ))

            try? await Task.sleep(nanoseconds: 200_000_000)
            dumpCanvasRegion(canvas, size: CGSize(width: 820, height: 480), to: outputDir.appendingPathComponent("canvas-3tools.png"))

            // 設定の変更がその場でストアに反映されることを確かめる。
            Preferences.overlayColor = .systemBlue
            Preferences.overlayLineWidth = 8
            coordinator.applyStylePreferences()
            check(store.lineWidth == 8 * scale, "設定画面の太さ変更がストアに反映された")

            // 起動(⌃⇧D) → 停止(Space) → 再開(⌃⇧D) → 終了(Esc) の流れを確かめる。
            coordinator.setClickThrough(true, showsHUD: false)
            check(coordinator.isClickThrough && canvasPanel.ignoresMouseEvents, "Space で一時停止し、下の画面へクリックを素通しする")
            check(store.annotations.count == 4, "一時停止中も描いた図（\(store.annotations.count) 件）が残っている")

            coordinator.activateOrResume(showsHUD: false)
            check(coordinator.isActive && !coordinator.isClickThrough && !canvasPanel.ignoresMouseEvents, "一時停止中の ⌃⇧D で描き込みを再開した")
            check(store.annotations.count == 4, "再開したあとも描いた図（\(store.annotations.count) 件）が消えずに残っている")

            coordinator.activateOrResume(showsHUD: false)
            check(coordinator.isActive && store.annotations.count == 4, "描き込み中に ⌃⇧D を押しても描いた図は消えない")

            // 全消去とアンドゥを確かめる。
            coordinator.clearAll(showsHUD: false)
            check(store.isEmpty, "全消去ですべての注釈を消せた")
            store.undo()
            check(store.annotations.count == 4, "全消去も ⌘Z で戻せた")

            // Esc 相当（dismiss）で終了することを確かめる。
            coordinator.dismiss()
            check(!coordinator.isActive && coordinator.canvasWindowID == nil, "描き込み中の Esc（dismiss）で終了した")

            // 設定の「描き込み」ページも PNG に書き出してレイアウトを確認する。
            Preferences.overlayColor = savedOverlayColor
            Preferences.overlayLineWidth = savedOverlayWidth
            SettingsWindowController.show(pane: .overlay)
            try? await Task.sleep(nanoseconds: 400_000_000)
            if let settingsWindow = NSApp.windows.first(where: { $0.title == "Shotter 設定" }) {
                dumpView(settingsWindow.contentView, to: outputDir.appendingPathComponent("settings-overlay.png"))
                settingsWindow.close()
            }

            let report = ([
                "checks_failed: \(failures.count)",
            ] + failures.map { "failure: \($0)" }).joined(separator: "\n") + "\n"
            try? report.write(to: outputDir.appendingPathComponent("report.txt"), atomically: true, encoding: .utf8)

            if !failures.isEmpty {
                exit(1)
            }
            NSApp.terminate(nil)
        }
    }

    @MainActor
    private static func dumpView(_ view: NSView?, to url: URL) {
        guard let view else { return }
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        if let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: url)
            log("  書き出し: \(url.path)")
        }
    }

    /// 透明なキャンバスの見え方が分かりやすいよう、スライド風の背景の上にキャンバスの左上領域を重ねて書き出す。
    @MainActor
    private static func dumpCanvasRegion(_ canvas: AnnotationCanvasView, size: CGSize, to url: URL) {
        let region = CGRect(
            origin: .zero,
            size: CGSize(width: min(size.width, canvas.bounds.width), height: min(size.height, canvas.bounds.height))
        )
        guard let canvasRep = canvas.bitmapImageRepForCachingDisplay(in: region) else { return }
        canvas.cacheDisplay(in: region, to: canvasRep)

        let scale: Int = 2
        guard let composite = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(region.width) * scale,
            pixelsHigh: Int(region.height) * scale,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return }
        composite.size = region.size

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: composite)

        NSColor(calibratedWhite: 0.96, alpha: 1).setFill()
        region.fill()

        let slideRect = region.insetBy(dx: 40, dy: 36)
        NSColor.white.setFill()
        NSBezierPath(roundedRect: slideRect, xRadius: 10, yRadius: 10).fill()

        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 26, weight: .bold),
            .foregroundColor: NSColor(calibratedWhite: 0.15, alpha: 1),
        ]
        ("2026 年度 第3四半期 施策レビュー" as NSString).draw(
            at: CGPoint(x: 120, y: region.height - 156),
            withAttributes: titleAttrs
        )

        let bodyAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 17, weight: .regular),
            .foregroundColor: NSColor(calibratedWhite: 0.25, alpha: 1),
        ]
        let bullets = [
            "・オンボーディング完了率が 62% → 78% に向上",
            "・応答速度の改善により離脱が 35% 減少",
            "・次スプリントで自動レポート出力を展開予定",
        ]
        for (i, line) in bullets.enumerated() {
            (line as NSString).draw(
                at: CGPoint(x: 130, y: region.height - 255 - CGFloat(i) * 42),
                withAttributes: bodyAttrs
            )
        }

        let overlayImage = NSImage(size: region.size)
        overlayImage.addRepresentation(canvasRep)
        overlayImage.draw(in: region)

        NSGraphicsContext.restoreGraphicsState()

        if let png = composite.representation(using: .png, properties: [:]) {
            try? png.write(to: url)
            log("  書き出し: \(url.path)")
        }
    }
}
#endif
