import AppKit
import SwiftUI

/// 画面の右上に出す「収録しますか？」などの確認。
///
/// macOS の通知センターは、公証していないアプリだと出ないことがあるので使わず、
/// アプリをアクティブにしないパネルで出す（会議のアプリからフォーカスを奪わない）。
/// フルスクリーンの会議の上にも出し、しばらく放っておくと自動で引っ込む（マウスが乗っている間は待つ）。
@MainActor
enum MeetingPromptPresenter {

    /// 出す確認の種類。同じ種類は 1 つだけ出す。
    enum Kind {
        /// 会議を見つけたので収録するか。
        case start
        /// 会議が終わったようなので止めるか。
        case end
        /// 自動の文字起こしに失敗した、などのお知らせ。
        case notice
    }

    struct Button {
        let title: String
        var isDefault = false
        let action: () -> Void
    }

    private static var panels: [Kind: NSPanel] = [:]
    private static var timeouts: [Kind: Task<Void, Never>] = [:]
    private static let lifetime: TimeInterval = 45

    static func isShowing(kind: Kind) -> Bool {
        panels[kind] != nil
    }

    static func show(kind: Kind, title: String, message: String, symbolName: String, buttons: [Button]) {
        dismiss(kind: kind)

        let model = PromptModel()
        let view = PromptView(
            model: model,
            title: title,
            message: message,
            symbolName: symbolName,
            buttons: buttons.map { button in
                Button(title: button.title, isDefault: button.isDefault) {
                    dismiss(kind: kind)
                    button.action()
                }
            },
            onClose: { dismiss(kind: kind) }
        )
        let hosting = NSHostingView(rootView: view)
        let size = hosting.fittingSize

        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return }
        // 他の確認が出ていれば、その下に並べる。
        let offset = panels.values.reduce(CGFloat(0)) { $0 + $1.frame.height + 10 }
        let origin = CGPoint(x: visible.maxX - size.width - 16, y: visible.maxY - size.height - 16 - offset)

        let panel = NSPanel(
            contentRect: CGRect(origin: origin, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.contentView = hosting
        panel.alphaValue = 0
        panels[kind] = panel
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            panel.animator().alphaValue = 1
        }

        timeouts[kind] = Task { @MainActor in
            var elapsed: TimeInterval = 0
            while elapsed < lifetime {
                try? await Task.sleep(nanoseconds: 500_000_000)
                if Task.isCancelled { return }
                if !model.isHovering { elapsed += 0.5 }
            }
            dismiss(kind: kind)
        }
    }

    static func dismiss(kind: Kind) {
        timeouts[kind]?.cancel()
        timeouts[kind] = nil
        guard let panel = panels.removeValue(forKey: kind) else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            panel.animator().alphaValue = 0
        } completionHandler: {
            panel.orderOut(nil)
        }
    }
}

@MainActor
private final class PromptModel: ObservableObject {
    @Published var isHovering = false
}

private struct PromptView: View {

    @ObservedObject var model: PromptModel
    let title: String
    let message: String
    let symbolName: String
    let buttons: [MeetingPromptPresenter.Button]
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: symbolName)
                    .font(.system(size: 22))
                    .foregroundStyle(.red)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                    Text(message)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                SwiftUI.Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("閉じる")
            }

            HStack(spacing: 6) {
                Spacer(minLength: 0)
                ForEach(Array(buttons.enumerated()), id: \.offset) { _, button in
                    if button.isDefault {
                        SwiftUI.Button(button.title, action: button.action)
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                    } else {
                        SwiftUI.Button(button.title, action: button.action)
                            .controlSize(.small)
                    }
                }
            }
        }
        .padding(14)
        .frame(width: 360)
        .background(
            VisualEffectBackground()
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08))
        )
        .onHover { model.isHovering = $0 }
    }
}

private struct VisualEffectBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}
