import AppKit
import Carbon.HIToolbox

/// ホットキーで起動できる操作。生の値がそのまま Carbon の EventHotKeyID になる。
enum HotKeyAction: UInt32, CaseIterable {
    case areaCapture = 1
    case windowCapture = 2
    case textRecognition = 3
    case screenRecording = 4
    case screenOverlay = 5
    case consultation = 6

    var title: String {
        switch self {
        case .areaCapture:     return "範囲キャプチャ"
        case .windowCapture:   return "ウィンドウキャプチャ"
        case .textRecognition: return "文字を読み取ってコピー"
        case .screenRecording: return "ウィンドウを収録"
        case .screenOverlay:   return "画面に描き込む"
        case .consultation:    return "収録中の会議について相談"
        }
    }
}

/// Carbon の RegisterEventHotKey でグローバルホットキーを登録する。
///
/// NSEvent のグローバルモニタと違い**アクセシビリティ権限が不要**なので、
/// 個人利用ビルドでも余計な許可を求めずに済む。
@MainActor
final class HotKeyManager {

    static let shared = HotKeyManager()

    /// 'SHOT' を署名として使う。
    private static let signature: OSType = 0x53_48_4F_54

    private var hotKeyRefs: [UInt32: EventHotKeyRef] = [:]
    private var handlers: [UInt32: () -> Void] = [:]
    private var eventHandlerRef: EventHandlerRef?

    private(set) var registeredCombos: [HotKeyAction: KeyCombo] = [:]

    private init() {}

    /// - Returns: 登録できたら true。他アプリが同じキーを押さえている場合は false。
    @discardableResult
    func register(_ combo: KeyCombo, for action: HotKeyAction, handler: @escaping () -> Void) -> Bool {
        unregister(action)
        installEventHandlerIfNeeded()

        var reference: EventHotKeyRef?
        let identifier = EventHotKeyID(signature: Self.signature, id: action.rawValue)
        let status = RegisterEventHotKey(
            combo.keyCode,
            combo.modifiers,
            identifier,
            GetApplicationEventTarget(),
            0,
            &reference
        )

        guard status == noErr, let reference else { return false }

        hotKeyRefs[action.rawValue] = reference
        handlers[action.rawValue] = handler
        registeredCombos[action] = combo
        return true
    }

    func unregister(_ action: HotKeyAction) {
        if let reference = hotKeyRefs.removeValue(forKey: action.rawValue) {
            UnregisterEventHotKey(reference)
        }
        handlers.removeValue(forKey: action.rawValue)
        registeredCombos.removeValue(forKey: action)
    }

    // MARK: - 一時的なキー

    /// 一時的に登録したキーの ID。HotKeyAction と重ならない範囲から振る。
    private var nextTemporaryID: UInt32 = 1000

    /// 範囲選択の Esc のように、ある操作の間だけ押さえたいキーを登録する。
    /// キーウィンドウやアプリの前面化に左右されずに届く。
    /// - Returns: 解除に使う ID。登録できなければ nil。
    func registerTemporary(keyCode: UInt32, modifiers: UInt32 = 0, handler: @escaping () -> Void) -> UInt32? {
        installEventHandlerIfNeeded()

        let id = nextTemporaryID
        nextTemporaryID += 1

        var reference: EventHotKeyRef?
        let identifier = EventHotKeyID(signature: Self.signature, id: id)
        let status = RegisterEventHotKey(keyCode, modifiers, identifier, GetApplicationEventTarget(), 0, &reference)
        guard status == noErr, let reference else { return nil }

        hotKeyRefs[id] = reference
        handlers[id] = handler
        return id
    }

    func unregisterTemporary(_ id: UInt32) {
        if let reference = hotKeyRefs.removeValue(forKey: id) {
            UnregisterEventHotKey(reference)
        }
        handlers.removeValue(forKey: id)
    }

    func unregisterAll() {
        for action in HotKeyAction.allCases { unregister(action) }
    }

    fileprivate func handleHotKeyPressed(id: UInt32) {
        handlers[id]?()
    }

    private func installEventHandlerIfNeeded() {
        guard eventHandlerRef == nil else { return }

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        InstallEventHandler(
            GetApplicationEventTarget(),
            hotKeyEventHandler,
            1,
            &eventType,
            nil,
            &eventHandlerRef
        )
    }
}

/// Carbon から呼ばれる C コールバック。メインスレッドへ渡し直す。
private func hotKeyEventHandler(
    handlerCall: EventHandlerCallRef?,
    event: EventRef?,
    userData: UnsafeMutableRawPointer?
) -> OSStatus {
    var identifier = EventHotKeyID()
    let status = GetEventParameter(
        event,
        UInt32(kEventParamDirectObject),
        UInt32(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &identifier
    )

    guard status == noErr else { return status }

    let id = identifier.id
    DispatchQueue.main.async {
        MainActor.assumeIsolated {
            HotKeyManager.shared.handleHotKeyPressed(id: id)
        }
    }
    return noErr
}
