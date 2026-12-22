import Carbon
import Foundation

/// System-wide hot keys through Carbon's RegisterEventHotKey, which needs no Accessibility
/// permission and reports both press and release (for push-to-talk).
final class HotKeys {
    static let shared = HotKeys()

    struct Binding {
        var pressed: () -> Void
        var released: () -> Void
    }

    fileprivate var bindings: [UInt32: Binding] = [:]
    private var refs: [EventHotKeyRef] = []
    private var installed = false

    static let control = UInt32(controlKey)
    static let controlOption = UInt32(controlKey | optionKey)

    func register(id: UInt32, keyCode: Int, modifiers: UInt32, pressed: @escaping () -> Void, released: @escaping () -> Void = {}) {
        installIfNeeded()
        bindings[id] = Binding(pressed: pressed, released: released)
        var ref: EventHotKeyRef?
        let hkID = EventHotKeyID(signature: OSType(0x5355_4954), id: id) // 'SUIT'
        let status = RegisterEventHotKey(UInt32(keyCode), modifiers, hkID, GetApplicationEventTarget(), 0, &ref)
        if status == noErr, let ref { refs.append(ref) } else { NSLog("Wingsuit: hot key \(id) not registered (\(status))") }
    }

    private func installIfNeeded() {
        guard !installed else { return }
        installed = true
        var types = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
        ]
        InstallEventHandler(GetApplicationEventTarget(), hotKeyHandler, 2, &types, nil, nil)
    }
}

private func hotKeyHandler(_ next: EventHandlerCallRef?, _ event: EventRef?, _ user: UnsafeMutableRawPointer?) -> OSStatus {
    guard let event else { return OSStatus(eventNotHandledErr) }
    var hk = EventHotKeyID()
    let st = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                               MemoryLayout<EventHotKeyID>.size, nil, &hk)
    guard st == noErr, let b = HotKeys.shared.bindings[hk.id] else { return OSStatus(eventNotHandledErr) }
    if GetEventKind(event) == UInt32(kEventHotKeyPressed) { b.pressed() } else { b.released() }
    return noErr
}
