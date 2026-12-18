import AppKit
import Carbon.HIToolbox

/// Zoom などでスライドを説明するときに、画面の上へ直接図を描き込むオーバーレイを管理する。
///
/// 画面上には邪魔なツールバーを一切出さず、フリーハンド・四角・直線の 3 ツールと
/// 「下の画面を操作（クリックスルー）」・全消去・終了をすべてキーボード（およびメニューバー）だけで扱う。
/// 線の色と太さは設定画面で決めた固定値を使う。
@MainActor
final class OverlayCoordinator: ObservableObject {

    static let shared = OverlayCoordinator()

    @Published private(set) var isActive = false
    /// true の間は描いた図を表示したままクリックを素通しし、下のアプリ（PowerPoint など）を操作できる。
    @Published private(set) var isClickThrough = false
    @Published private(set) var currentTool: OverlayTool = Preferences.overlayDefaultTool

    private(set) var store: AnnotationStore?
    private(set) var canvasPanel: OverlayCanvasPanel?

    private var targetDisplayID: CGDirectDisplayID?
    private var keyMonitor: Any?
    private var screenObserver: NSObjectProtocol?
    /// 描き込みモード中だけ押さえる Esc キー（フォーカスが外れていても確実に閉じられるようにする）。
    private var escapeHotKeyID: UInt32?

    private static let placeholderImage: CGImage = {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let context = CGContext(
            data: nil,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.clear(CGRect(x: 0, y: 0, width: 1, height: 1))
        return context.makeImage()!
    }()

    private init() {}

    /// 撮影時に除外しないよう、オーバーレイのキャンバスウィンドウ ID を返す。
    var canvasWindowID: CGWindowID? {
        guard isActive, let number = canvasPanel?.windowNumber, number > 0 else { return nil }
        return CGWindowID(number)
    }

    var hotKeyDisplayString: String {
        HotKeyManager.shared.registeredCombos[.screenOverlay]?.displayString ?? "⌃⇧D"
    }

    /// ホットキー（既定 ⌃⇧D）を押したときの動作。
    /// - 未起動 → 描き込みを起動
    /// - 一時停止中（Space で下の画面を操作中）→ 図を残したまま描き込みを再開
    /// - 描き込み中 → 誤って押しても描いた図を消さず、描き込みを継続（終了は Esc）
    func activateOrResume(showsHUD: Bool = true) {
        if !isActive {
            present(showsHUD: showsHUD)
        } else if isClickThrough {
            setClickThrough(false, showsHUD: showsHUD)
        } else {
            focusCanvas()
            if showsHUD {
                showOverlayHUD(
                    "描き込み中: \(currentTool.title)（Space:停止 / Esc:終了）",
                    symbolName: currentTool.symbolName,
                    duration: 2.0
                )
            }
        }
    }

    func present(on preferredScreen: NSScreen? = nil, showsHUD: Bool = true) {
        if isActive {
            if isClickThrough { setClickThrough(false, showsHUD: showsHUD) }
            return
        }

        // 範囲選択や収録前のバーが出ている最中は重なって操作できなくなるので受け付けない。
        guard !CaptureCoordinator.shared.isBusy, !RecordingCoordinator.shared.isSettingUp else {
            NSSound.beep()
            return
        }

        guard let screen = preferredScreen ?? EditorWindowController.screenUnderMouse() ?? NSScreen.screens.first else {
            NSSound.beep()
            return
        }

        let initialTool = Preferences.overlayDefaultTool
        currentTool = initialTool

        let newStore = makeStore(for: screen, tool: initialTool)
        store = newStore
        targetDisplayID = screen.displayID
        isClickThrough = false
        isActive = true

        let canvas = OverlayCanvasPanel(frame: screen.frame, store: newStore)
        canvasPanel = canvas

        installKeyMonitor()
        installScreenObserver()
        updateEscapeHotKey()

        canvas.contentView?.layoutSubtreeIfNeeded()
        canvas.display()
        canvas.orderFrontRegardless()
        focusCanvas()

        if showsHUD {
            showOverlayHUD(
                "描き込み: \(initialTool.title)（1:ペン 2:四角 3:直線 / Space:停止 / Esc:終了）",
                symbolName: initialTool.symbolName,
                duration: 3.0
            )
        }
    }

    func dismiss() {
        guard isActive else { return }

        unregisterEscapeHotKey()
        removeKeyMonitor()
        removeScreenObserver()

        canvasPanel?.orderOut(nil)
        canvasPanel = nil
        store = nil
        targetDisplayID = nil
        isClickThrough = false
        isActive = false
    }

    func selectTool(_ tool: OverlayTool, showsHUD: Bool = true) {
        guard isActive, let store else { return }
        currentTool = tool
        store.tool = tool.annotationTool
        if isClickThrough {
            setClickThrough(false, showsHUD: false)
        } else {
            focusCanvas()
        }
        if showsHUD {
            showOverlayHUD(tool.title, symbolName: tool.symbolName, duration: 1.6)
        }
    }

    func setClickThrough(_ clickThrough: Bool, showsHUD: Bool = true) {
        guard isActive, isClickThrough != clickThrough else { return }

        isClickThrough = clickThrough
        canvasPanel?.setClickThrough(clickThrough)
        updateEscapeHotKey()

        if clickThrough {
            canvasPanel?.resignKey()
            if showsHUD {
                showOverlayHUD(
                    "一時停止 — 下の画面を操作できます（\(hotKeyDisplayString) で再開）",
                    symbolName: "hand.point.up.left.fill",
                    duration: 2.6
                )
            }
        } else {
            focusCanvas()
            if showsHUD {
                showOverlayHUD(
                    "描き込み再開: \(currentTool.title)（Space:停止 / Esc:終了）",
                    symbolName: currentTool.symbolName,
                    duration: 2.2
                )
            }
        }
    }

    func clearAll(showsHUD: Bool = true) {
        guard isActive, let store, !store.isEmpty else { return }
        store.removeAll()
        if showsHUD {
            showOverlayHUD("すべて消去", symbolName: "trash", duration: 1.6)
        }
    }

    /// 設定画面で色や太さを変えたとき、開いているオーバーレイにもすぐ反映する。
    func applyStylePreferences() {
        guard let store else { return }
        store.color = Preferences.overlayColor
        store.lineWidth = max(Preferences.overlayLineWidth * store.pixelScale, 1)
    }

    func focusCanvas() {
        guard let canvasPanel, !isClickThrough else { return }
        canvasPanel.makeKeyAndOrderFront(nil)
        canvasPanel.makeFirstResponder(canvasPanel.canvasView)
    }

    // MARK: - Private

    private func makeStore(for screen: NSScreen, tool: OverlayTool) -> AnnotationStore {
        let scale = max(screen.backingScaleFactor, 1)
        let pointSize = screen.frame.size
        let pixelSize = CGSize(
            width: max((pointSize.width * scale).rounded(), 1),
            height: max((pointSize.height * scale).rounded(), 1)
        )
        let newStore = AnnotationStore(
            image: Self.placeholderImage,
            pointSize: pointSize,
            imageSize: pixelSize
        )
        // 静止画エディタ側の線幅設定（Preferences.lineWidth）を上書きしないようにする。
        newStore.persistsStylePreferences = false
        newStore.hasShadow = false
        newStore.hasRoundedCorners = false
        newStore.color = Preferences.overlayColor
        newStore.lineWidth = max(Preferences.overlayLineWidth * scale, 1)
        newStore.tool = tool.annotationTool
        return newStore
    }

    /// 画面共有や収録には写らない HUD を短時間だけ出す。
    private func showOverlayHUD(_ message: String, symbolName: String, duration: TimeInterval) {
        HUDPresenter.show(
            message,
            symbolName: symbolName,
            duration: duration,
            hiddenFromCapture: true,
            level: OverlayCanvasPanel.hudLevel
        )
    }

    // MARK: - キー操作

    private func updateEscapeHotKey() {
        if isActive, !isClickThrough {
            guard escapeHotKeyID == nil else { return }
            escapeHotKeyID = HotKeyManager.shared.registerTemporary(keyCode: UInt32(kVK_Escape)) { [weak self] in
                guard let self else { return }
                // 設定ウィンドウなど他の Shotter ウィンドウを触っている最中の Esc は邪魔しない。
                if let keyWindow = NSApp.keyWindow, keyWindow !== self.canvasPanel {
                    return
                }
                self.dismiss()
            }
        } else {
            unregisterEscapeHotKey()
        }
    }

    private func unregisterEscapeHotKey() {
        guard let escapeHotKeyID else { return }
        HotKeyManager.shared.unregisterTemporary(escapeHotKeyID)
        self.escapeHotKeyID = nil
    }

    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.isActive, !self.isClickThrough else { return event }
            guard event.window === self.canvasPanel else { return event }
            return self.handleKeyDown(event) ? nil : event
        }
    }

    private func removeKeyMonitor() {
        guard let keyMonitor else { return }
        NSEvent.removeMonitor(keyMonitor)
        self.keyMonitor = nil
    }

    private func handleKeyDown(_ event: NSEvent) -> Bool {
        guard let store else { return false }

        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let hasCommand = flags.contains(.command)
        let hasControl = flags.contains(.control)
        let hasShift = flags.contains(.shift)
        let hasOption = flags.contains(.option)

        // ⌘Z / ⇧⌘Z / ⌃Z / ⌃Y / ⌘W
        if (hasCommand || hasControl), !hasOption {
            switch event.keyCode {
            case 6: // Z
                if hasShift { store.redo() } else { store.undo() }
                return true
            case 16: // Y
                store.redo()
                return true
            case 13 where hasCommand && !hasControl && !hasShift: // ⌘W
                dismiss()
                return true
            default:
                return false
            }
        }

        guard !hasCommand, !hasControl, !hasOption else { return false }

        switch Int(event.keyCode) {
        case kVK_Escape:
            dismiss()
            return true
        case kVK_Space:
            setClickThrough(true)
            return true
        case kVK_Delete, kVK_ForwardDelete:
            clearAll()
            return true
        default:
            break
        }

        guard let character = event.charactersIgnoringModifiers?.lowercased().first else {
            return false
        }

        if let tool = OverlayTool.matching(character: character) {
            selectTool(tool)
            return true
        }

        switch character {
        case "p":
            setClickThrough(true)
            return true
        case "c":
            clearAll()
            return true
        default:
            return false
        }
    }

    // MARK: - ディスプレイ構成の変化

    private func installScreenObserver() {
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleScreenParametersChanged()
            }
        }
    }

    private func removeScreenObserver() {
        guard let screenObserver else { return }
        NotificationCenter.default.removeObserver(screenObserver)
        self.screenObserver = nil
    }

    private func handleScreenParametersChanged() {
        guard isActive, let canvasPanel else { return }
        let screens = NSScreen.screens
        guard let screen = screens.first(where: { $0.displayID == targetDisplayID }) ?? screens.first else {
            dismiss()
            return
        }
        guard canvasPanel.frame != screen.frame || screen.displayID != targetDisplayID else { return }
        targetDisplayID = screen.displayID
        let newStore = makeStore(for: screen, tool: currentTool)
        store = newStore
        canvasPanel.attach(store: newStore, frame: screen.frame)
        canvasPanel.setClickThrough(isClickThrough)
    }
}
