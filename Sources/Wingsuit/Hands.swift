import AppKit
import ApplicationServices
import SuitCore

/// Mouse, keyboard and window focus. Every event carries a mark, so the watcher in `Interrupts` can
/// tell Wingsuit's own input from the user's.
enum Hands {
    static let mark: Int64 = 0x57494E47 // "WING"
    private static let source = CGEventSource(stateID: .combinedSessionState)

    private static func post(_ e: CGEvent?, to pid: pid_t? = nil) {
        guard let e else { return }
        e.setIntegerValueField(.eventSourceUserData, value: mark)
        if let pid { e.postToPid(pid) } else { e.post(tap: .cghidEventTap) }
    }

    /// Brings an app (and window) to the front. Returns whether macOS actually did it.
    @discardableResult
    static func activate(_ app: NSRunningApplication, window: AXUIElement?, reader: AppReader) async -> Bool {
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != app.processIdentifier {
            await MainActor.run { _ = app.activate() }
            _ = try? await reader.on { reader.appElement(app.processIdentifier).set(kAXFrontmostAttribute, kCFBooleanTrue) }
        }
        if let window { _ = try? await reader.on { AXUIElementPerformAction(window, kAXRaiseAction as CFString) } }
        for _ in 0..<20 {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    /// Counts real key presses only, not the ones Wingsuit makes.
    static var secondsSinceUserTyped: Double { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown) }

    static func click(_ p: CGPoint, count: Int, right: Bool) async {
        let back = CGEvent(source: nil)?.location
        let down: CGEventType = right ? .rightMouseDown : .leftMouseDown, up: CGEventType = right ? .rightMouseUp : .leftMouseUp
        let button: CGMouseButton = right ? .right : .left
        post(CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: button))
        try? await Task.sleep(for: .milliseconds(40))
        for n in 1...max(1, min(3, count)) {
            for t in [down, up] {
                let e = CGEvent(mouseEventSource: source, mouseType: t, mouseCursorPosition: p, mouseButton: button)
                e?.setIntegerValueField(.mouseEventClickState, value: Int64(n))
                post(e)
                try? await Task.sleep(for: .milliseconds(25))
            }
        }
        // Give the pointer back to the user, unless a context menu is now open under it.
        if let back, !right {
            try? await Task.sleep(for: .milliseconds(60))
            post(CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: back, mouseButton: .left))
        }
    }

    static func drag(from a: CGPoint, to b: CGPoint) async {
        func ev(_ t: CGEventType, _ p: CGPoint) { post(CGEvent(mouseEventSource: source, mouseType: t, mouseCursorPosition: p, mouseButton: .left)) }
        ev(.mouseMoved, a)
        try? await Task.sleep(for: .milliseconds(60))
        ev(.leftMouseDown, a)
        try? await Task.sleep(for: .milliseconds(120))
        for i in 1...16 {
            let t = CGFloat(i) / 16
            ev(.leftMouseDragged, CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t))
            try? await Task.sleep(for: .milliseconds(16))
        }
        try? await Task.sleep(for: .milliseconds(120))
        ev(.leftMouseUp, b)
    }

    static func scroll(at p: CGPoint, dx: Int32, dy: Int32) async {
        let back = CGEvent(source: nil)?.location
        post(CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left))
        try? await Task.sleep(for: .milliseconds(30))
        for _ in 0..<8 {
            post(CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: dy / 8, wheel2: dx / 8, wheel3: 0))
            try? await Task.sleep(for: .milliseconds(12))
        }
        if let back { post(CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: back, mouseButton: .left)) }
    }

    static func key(_ k: KeyCombo, to pid: pid_t?) async {
        var flags: CGEventFlags = []
        if k.cmd { flags.insert(.maskCommand) }
        if k.shift { flags.insert(.maskShift) }
        if k.option { flags.insert(.maskAlternate) }
        if k.control { flags.insert(.maskControl) }
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: source, virtualKey: k.code, keyDown: down)
            e?.flags = flags
            post(e, to: pid)
            try? await Task.sleep(for: .milliseconds(12))
        }
    }

    /// Types text one character at a time: some apps (Calculator, terminals) keep only the first
    /// character of a longer piece. Known characters carry their real key code too, for apps that read
    /// that instead of the text. `keepGoing` is checked throughout, so Stop works mid-paragraph.
    static func type(_ text: String, to pid: pid_t?, keepGoing: () -> Bool) async -> Bool {
        for ch in text {
            if !keepGoing() { return false }
            if ch.isNewline || ch == "\t" {
                await key(try! KeyCombo(ch == "\t" ? "tab" : "return"), to: pid)
                continue
            }
            let units = Array(String(ch).utf16)
            let code = ch == " " ? 49 : KeyCombo.plainCode(ch) ?? 0
            for down in [true, false] {
                let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
                e?.flags = []
                e?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                post(e, to: pid)
            }
            try? await Task.sleep(for: .milliseconds(3))
        }
        return true
    }
}

/// Notices the user's own hands: Esc twice stops everything; a click or a key while Claude is acting
/// means they took over.
@MainActor
final class Interrupts {
    var onStop: (() -> Void)?
    private(set) var userActedAt = Date.distantPast
    private var monitors: [Any] = []
    private var lastEsc = Date.distantPast

    func start() {
        guard monitors.isEmpty else { return }
        let see: (NSEvent) -> Void = { [weak self] e in
            let synthetic = e.cgEvent?.getIntegerValueField(.eventSourceUserData) == Hands.mark
            guard !synthetic else { return }
            let esc = e.type == .keyDown && e.keyCode == 53
            MainActor.assumeIsolated { self?.saw(esc: esc) }
        }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown], handler: see) { monitors.append(m) }
        if let m = NSEvent.addLocalMonitorForEvents(matching: [.keyDown], handler: { e in
            if e.keyCode == 53 { see(e) }
            return e
        }) { monitors.append(m) }
    }

    /// Key monitors only work once Accessibility is on, so they are installed again when it is.
    func restart() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        start()
    }

    private func saw(esc: Bool) {
        userActedAt = Date()
        guard esc else { return }
        if Date().timeIntervalSince(lastEsc) < 1 { lastEsc = .distantPast; onStop?() } else { lastEsc = Date() }
    }
}
