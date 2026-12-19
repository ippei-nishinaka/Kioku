import AppKit
import Combine

/// 画面への描き込みで使う 3 種類のツール。
enum OverlayTool: String, CaseIterable, Identifiable {
    case freehand
    case rectangle
    case line

    var id: String { rawValue }

    var title: String {
        switch self {
        case .freehand:  return "フリーハンド"
        case .rectangle: return "四角"
        case .line:      return "直線"
        }
    }

    var symbolName: String {
        switch self {
        case .freehand:  return "scribble"
        case .rectangle: return "rectangle"
        case .line:      return "line.diagonal"
        }
    }

    /// 左手だけで迷わず切り替えられる数字キー。
    var numberKey: Character {
        switch self {
        case .freehand:  return "1"
        case .rectangle: return "2"
        case .line:      return "3"
        }
    }

    /// 静止画エディタと共通の頭文字キー（Draw / Rectangle / Line）。
    var letterKey: Character {
        switch self {
        case .freehand:  return "d"
        case .rectangle: return "r"
        case .line:      return "l"
        }
    }

    var shortcutLabel: String {
        "\(numberKey) / \(String(letterKey).uppercased())"
    }

    var annotationTool: AnnotationTool {
        switch self {
        case .freehand:  return .freehand
        case .rectangle: return .rectangle
        case .line:      return .line
        }
    }

    static func matching(character: Character) -> OverlayTool? {
        allCases.first { $0.numberKey == character || $0.letterKey == character }
    }
}

/// 画面全体に重ねて図を描くための透明なパネル。
///
/// - 画面上にはツールバーを出さず、このパネル 1 枚だけを重ねる。
/// - `.nonactivatingPanel` にすることで、PowerPoint や Keynote のスライドショーを
///   非アクティブにしたり終了させたりせずに、上から図を描き込める。
/// - `sharingType` は `.readOnly` なので、画面全体（または範囲）の共有・収録には描いた図だけがそのまま写る。
@MainActor
final class OverlayCanvasPanel: NSPanel {

    /// ポップアップメニュー（`.popUpMenu` = 101）より下、かつ通常ウィンドウやスライドショー（〜26）より上に出す。
    static let windowLevel = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue - 2)
    /// 操作案内用の HUD をキャンバスのすぐ上に出すためのレベル。
    static let hudLevel = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue - 1)

    /// 完全に透明（alpha = 0）だと macOS がクリックを下のウィンドウへ素通しするため、
    /// 描き込み中は目に見えず色も変えない極小の白アルファ（1/255 相当）を敷いてマウス入力を受け取る。
    private static let hitTestableBackground = NSColor(white: 1, alpha: 0.005)

    let canvasView = AnnotationCanvasView()
    private var storeCancellable: AnyCancellable?

    init(frame: CGRect, store: AnnotationStore) {
        super.init(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isOpaque = false
        backgroundColor = Self.hitTestableBackground
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        acceptsMouseMovedEvents = true
        ignoresMouseEvents = false
        sharingType = .readOnly
        level = Self.windowLevel
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        canvasView.frame = CGRect(origin: .zero, size: frame.size)
        canvasView.autoresizingMask = [.width, .height]
        canvasView.drawsSourceImage = false
        canvasView.drawsSurroundingBackground = false
        canvasView.canvasInset = 0
        canvasView.store = store
        contentView = canvasView

        bind(to: store)
    }

    func attach(store: AnnotationStore, frame: CGRect) {
        setFrame(frame, display: false)
        canvasView.store = store
        bind(to: store)
        canvasView.needsDisplay = true
    }

    private func bind(to store: AnnotationStore) {
        storeCancellable = store.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.invalidateCursorRects(for: self.canvasView)
                self.canvasView.needsDisplay = true
            }
    }

    /// 描き込みモードと、下のアプリをそのまま触れる一時停止（クリックスルー）を切り替える。
    func setClickThrough(_ clickThrough: Bool) {
        ignoresMouseEvents = clickThrough
        backgroundColor = clickThrough ? .clear : Self.hitTestableBackground
    }

    /// 別ディスプレイを触ったあとに描き始めたときも、その 1 画目からキー操作（1〜3 / Space / C / Esc）が効くようにする。
    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown, !ignoresMouseEvents, !isKeyWindow {
            makeKeyAndOrderFront(nil)
            makeFirstResponder(canvasView)
        }
        super.sendEvent(event)
    }

    /// メニューバーの領域も含めて画面全体を覆えるよう、AppKit による位置補正を止める。
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }

    override var canBecomeKey: Bool { !ignoresMouseEvents }

    override var canBecomeMain: Bool { false }

    // MARK: - メニューからの ⌘Z / ⇧⌘Z

    @objc func undo(_ sender: Any?) {
        canvasView.store?.undo()
    }

    @objc func redo(_ sender: Any?) {
        canvasView.store?.redo()
    }
}
