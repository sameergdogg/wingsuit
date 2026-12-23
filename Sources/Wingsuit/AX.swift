import AppKit
import ApplicationServices
import SuitCore

/// Thin, typed access to the Accessibility API.
extension AXUIElement {
    func attr(_ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(self, name as CFString, &v) == .success ? v : nil
    }

    func string(_ name: String) -> String? { attr(name) as? String }
    func bool(_ name: String) -> Bool? { attr(name) as? Bool }

    func element(_ name: String) -> AXUIElement? {
        guard let v = attr(name), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    func elements(_ name: String) -> [AXUIElement] { (attr(name) as? [AXUIElement]) ?? [] }

    var frame: CGRect? {
        guard let p = attr(kAXPositionAttribute), let s = attr(kAXSizeAttribute) else { return nil }
        return Self.rect(p, s)
    }

    static func rect(_ p: CFTypeRef, _ s: CFTypeRef) -> CGRect? {
        guard CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var o = CGPoint.zero, z = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &o), AXValueGetValue(s as! AXValue, .cgSize, &z) else { return nil }
        return CGRect(origin: o, size: z)
    }

    var actions: [String] {
        var a: CFArray?
        return AXUIElementCopyActionNames(self, &a) == .success ? (a as? [String] ?? []) : []
    }

    var pid: pid_t {
        var p: pid_t = 0
        AXUIElementGetPid(self, &p)
        return p
    }

    @discardableResult
    func set(_ name: String, _ value: CFTypeRef) -> Bool { AXUIElementSetAttributeValue(self, name as CFString, value) == .success }

    /// Several attributes in one round trip; missing ones come back nil.
    func batch(_ names: [String]) -> [CFTypeRef?] {
        var out: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(self, names as CFArray, AXCopyMultipleAttributeOptions(), &out) == .success,
            let a = out as? [CFTypeRef], a.count == names.count
        else { return Array(repeating: nil, count: names.count) }
        return a.map { v in
            if v is NSNull { return nil }
            if CFGetTypeID(v) == AXValueGetTypeID(), AXValueGetType(v as! AXValue) == .axError { return nil }
            return v
        }
    }
}

/// AXUIElement as a dictionary key, so the same control keeps the same ref number.
struct ElementKey: Hashable {
    let element: AXUIElement
    static func == (a: Self, b: Self) -> Bool { CFEqual(a.element, b.element) }
    func hash(into h: inout Hasher) { h.combine(CFHash(element)) }
}

/// One control Claude can refer to.
struct Control {
    let element: AXUIElement
    let pid: pid_t
    var role: String
    var label: String
    var secure: Bool
}

/// Everything read from one app's window.
struct Snapshot {
    var app: AppFacts
    var pid: pid_t
    var window: AXUIElement?
    var windowFrame: CGRect?
    var otherWindows: [String] = []
    var items: [OutlineItem] = []
    var truncated = false
    /// Something was left out because it is scrolled out of view.
    var offscreen = false
    var focusedLabel = ""
    var focusedSecure = false

    var header: String {
        var h = "App: \(app.name). Window: " + (window == nil ? "none open" : "\"\(OutlineItem.clean(app.windowTitle, 160))\"")
        if !otherWindows.isEmpty { h += ". Other windows: " + otherWindows.prefix(8).map { "\"\(OutlineItem.clean($0, 80))\"" }.joined(separator: ", ") }
        return h
    }

    /// Everything in the window as text to read.
    var prose: String {
        let p = Outline.prose(items)
        return header + "\n" + p.text + (p.cut || truncated ? "\n… it goes on. Use find to look for something specific." : "")
    }

    var text: String {
        var t = header + "\n" + items.map(\.line).joined(separator: "\n")
        if items.isEmpty { t += window == nil ? "" : "(no readable controls; use a screenshot)" }
        if truncated { t += "\n… more not listed. Use find, or scroll." }
        if offscreen { t += "\n(Only the part in view is listed. There is more above or below: look with whole true to read all of it, or find to search it.)" }
        return t
    }
}

/// Reads app windows through Accessibility and hands out stable ref numbers. All AX traffic runs on
/// one serial queue: calls block, and a hung app must not freeze the overlay.
final class AppReader: @unchecked Sendable {
    let queue = DispatchQueue(label: "wingsuit.ax", qos: .userInitiated)
    private var refs: [ElementKey: Int] = [:]
    private var controls: [Int: Control] = [:]
    private var nextRef = 1
    private var opened = Set<pid_t>()

    func on<T>(_ body: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { c in queue.async { c.resume(with: Result { try body() }) } }
    }

    func reset() { queue.async { self.refs = [:]; self.controls = [:]; self.nextRef = 1 } }

    // The rest runs on `queue`.

    func control(_ ref: Int) throws -> Control {
        guard let c = controls[ref] else { throw SuitError("no control [\(ref)]; call look for current refs") }
        return c
    }

    /// The control behind a ref, or the one that took its place: apps rebuild a dialog each time it opens. Only
    /// when exactly one live control has the same role and name, so a ref can't slide onto something else.
    func current(_ ref: Int) throws -> Control {
        let c = try control(ref)
        if c.element.attr(kAXRoleAttribute) != nil { return c }
        guard let app = NSRunningApplication(processIdentifier: c.pid), let s = try? snapshot(app) else { throw SuitError("[\(ref)] is gone; look again") }
        let same = s.items.filter { $0.role == c.role && $0.label == c.label }
        guard same.count == 1, let n = controls[same[0].ref] else { throw SuitError("[\(ref)] is gone; look again") }
        controls[ref] = n
        return n
    }

    /// Which window has the keyboard, and what is attached to it. Changes when a dialog opens or closes.
    func front(of pid: pid_t) -> Int {
        let app = appElement(pid)
        var h = Hasher()
        if let w = app.element(kAXFocusedWindowAttribute) {
            h.combine(CFHash(w))
            h.combine(w.string(kAXTitleAttribute))
            h.combine(w.elements(kAXChildrenAttribute).filter { $0.string(kAXRoleAttribute) == kAXSheetRole }.count)
        }
        h.combine(app.elements(kAXWindowsAttribute).count)
        return h.finalize()
    }

    func appElement(_ pid: pid_t) -> AXUIElement {
        let a = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(a, 1.0)
        return a
    }

    /// Chromium and Electron build their accessibility tree only once a client asks for it. Chrome
    /// reports an error for the call and does it anyway. Returns true the first time, when the tree
    /// needs a moment to appear.
    private func wakeWebTree(_ app: NSRunningApplication, _ ax: AXUIElement) -> Bool {
        guard opened.insert(app.processIdentifier).inserted, let url = app.bundleURL else { return false }
        let fw = url.appendingPathComponent("Contents/Frameworks")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: fw.path)) ?? []
        if names.contains("Electron Framework.framework") {
            ax.set("AXManualAccessibility", kCFBooleanTrue)
            return true
        }
        if names.contains(where: { $0.hasSuffix(" Framework.framework") && ($0.contains("Chrom") || $0.contains("Brave") || $0.contains("Edge") || $0.contains("Arc") || $0.contains("Vivaldi") || $0.contains("Opera")) }) {
            ax.set("AXEnhancedUserInterface", kCFBooleanTrue)
            return true
        }
        return false
    }

    private static func hasPage(_ e: AXUIElement, depth: Int) -> Bool {
        if e.string(kAXRoleAttribute) == "AXWebArea" { return !e.elements(kAXChildrenAttribute).isEmpty }
        return depth < 14 && e.elements(kAXChildrenAttribute).contains { hasPage($0, depth: depth + 1) }
    }

    func snapshot(_ app: NSRunningApplication, find: String? = nil, whole: Bool = false, limit: Int = 260) throws -> Snapshot {
        let bundle = app.bundleIdentifier ?? ""
        let name = app.localizedName ?? bundle
        if Risk.isOffLimits(bundle) { throw SuitError("\(name) holds passwords, so Wingsuit doesn't read or use it. Ask the user to do this part.") }
        let ax = appElement(app.processIdentifier)
        if wakeWebTree(app, ax) {
            // The page shows up a moment later: wait for it, but not for windows that have none.
            let end = Date().addingTimeInterval(3)
            while Date() < end {
                Thread.sleep(forTimeInterval: 0.2)
                if let w = ax.element(kAXFocusedWindowAttribute) ?? ax.elements(kAXWindowsAttribute).first, Self.hasPage(w, depth: 0) { break }
            }
            Thread.sleep(forTimeInterval: 0.15)
        }
        var s = Snapshot(app: AppFacts(name: name, bundleID: bundle), pid: app.processIdentifier)
        let windows = ax.elements(kAXWindowsAttribute)
        let window = ax.element(kAXFocusedWindowAttribute) ?? ax.element(kAXMainWindowAttribute) ?? windows.first
        s.window = window
        s.windowFrame = window?.frame
        s.app.windowTitle = window?.string(kAXTitleAttribute) ?? ""
        s.otherWindows = windows.filter { w in window.map { !CFEqual(w, $0) } ?? true }.compactMap { $0.string(kAXTitleAttribute) }.filter { !$0.isEmpty }

        let focused = ax.element(kAXFocusedUIElementAttribute)
        if let f = focused {
            s.focusedLabel = [f.string(kAXTitleAttribute), f.string(kAXDescriptionAttribute), f.string(kAXPlaceholderValueAttribute)].compactMap { $0 }.first { !$0.isEmpty } ?? ""
            s.focusedSecure = f.string(kAXSubroleAttribute) == kAXSecureTextFieldSubrole
        }
        var walk = Walk(focused: focused, find: find?.lowercased(), whole: whole || find != nil, limit: whole ? 12_000 : limit, deadline: Date().addingTimeInterval(whole || find != nil ? 8 : 2.5))
        // Open menus and pop-ups hang off the app, not the window.
        for c in ax.elements(kAXChildrenAttribute) where c.string(kAXRoleAttribute) == kAXMenuRole { visit(c, clip: nil, depth: 0, &walk, &s) }
        if let w = window {
            for c in w.elements(kAXChildrenAttribute) { visit(c, clip: s.windowFrame, depth: 0, &walk, &s) }
        }
        s.truncated = walk.truncated
        s.offscreen = walk.offscreen
        return s
    }

    private struct Walk {
        var focused: AXUIElement?
        var find: String?
        var whole: Bool
        var limit: Int
        var deadline: Date
        var visited = 0
        var truncated = false
        var offscreen = false
    }

    private static let wanted = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXPositionAttribute, kAXSizeAttribute,
        kAXEnabledAttribute, kAXSelectedAttribute, kAXChildrenAttribute, kAXPlaceholderValueAttribute, kAXHelpAttribute, kAXVisibleRowsAttribute, kAXTitleUIElementAttribute,
    ] as [String]

    private static let roles: [String: String] = [
        kAXButtonRole: "button", kAXTextFieldRole: "field", kAXTextAreaRole: "text area", kAXStaticTextRole: "text", "AXLink": "link", kAXCheckBoxRole: "checkbox",
        kAXRadioButtonRole: "radio", kAXPopUpButtonRole: "popup", kAXMenuButtonRole: "menu button", kAXComboBoxRole: "combo box", kAXSliderRole: "slider",
        kAXRowRole: "row", kAXImageRole: "image", "AXHeading": "heading", kAXDisclosureTriangleRole: "disclosure", kAXMenuItemRole: "menu item",
        kAXIncrementorRole: "stepper", kAXCellRole: "cell", kAXColorWellRole: "color well", "AXDateTimeArea": "date field", kAXProgressIndicatorRole: "progress",
        "AXDateField": "date field", "AXTimeField": "time field", kAXSheetRole: "dialog", "AXWebArea": "page", kAXGroupRole: "group",
    ]
    private static let interactive: Set<String> = ["button", "field", "text area", "link", "checkbox", "radio", "popup", "menu button", "combo box", "slider", "disclosure", "menu item", "stepper", "switch", "tab", "date field", "time field", "color well"]

    private func visit(_ e: AXUIElement, clip: CGRect?, depth: Int, _ w: inout Walk, _ s: inout Snapshot) {
        if w.truncated || depth > 60 { return }
        w.visited += 1
        if s.items.count >= w.limit || w.visited > (w.whole ? 60_000 : 6000) || Date() > w.deadline { w.truncated = true; return }
        let v = e.batch(Self.wanted)
        guard let axRole = v[0] as? String else { return }
        let subrole = v[1] as? String ?? ""
        let frame = v[5].flatMap { p in v[6].flatMap { AXUIElement.rect(p, $0) } } ?? .zero
        let isMenu = axRole == kAXMenuRole || axRole == kAXMenuItemRole
        let sized = frame.width > 1 && frame.height > 1
        // Scrolled out of view: skip it and what's inside, unless all of it was asked for.
        if let clip, sized, !isMenu, !w.whole, !frame.intersects(clip) { w.offscreen = true; return }
        // Chrome reports what is scrolled out of view as a sliver instead of off screen.
        if clip != nil, !sized, !w.whole, frame != .zero, v[0] as? String == kAXStaticTextRole { w.offscreen = true }
        var inner = clip
        if sized, let c = clip, axRole == kAXScrollAreaRole || axRole == "AXWebArea" { inner = c.intersection(frame) }

        var role = Self.roles[axRole]
        if subrole == "AXSwitch" || subrole == "AXToggle" { role = "switch" }
        if subrole == "AXTabButton" || (axRole == kAXRadioButtonRole && subrole.contains("Tab")) { role = "tab" }
        let secure = subrole == kAXSecureTextFieldSubrole
        let children = (v[9] as? [AXUIElement]) ?? []

        func text(_ i: Int) -> String? { (v[i] as? String).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 } }
        var label = text(2) ?? text(3) ?? ""
        var value: String?
        var flags: [String] = []
        var descend = true

        switch role {
        case "text", "heading":
            label = text(4) ?? label
            if label.isEmpty, role == "heading" { label = gather(children, words: 6) }
            descend = role == "text" ? false : label.isEmpty
        case "field", "text area", "combo box", "date field", "time field":
            if label.isEmpty { label = (v[13].flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement).string(kAXValueAttribute) : nil }) ?? text(10) ?? text(11) ?? "" }
            value = secure ? nil : text(4)
            if secure { flags.append("password, hidden") }
            descend = role == "combo box"
        case "checkbox", "switch":
            if let n = v[4] as? NSNumber { flags.append(n.intValue == 0 ? "off" : n.intValue == 1 ? "on" : "mixed") }
            if label.isEmpty { label = gather(children, words: 4) }
            if label.isEmpty { label = text(11) ?? "" }
            descend = false
        case "radio", "tab":
            if (v[4] as? NSNumber)?.boolValue == true { flags.append("selected") }
            if label.isEmpty { label = gather(children, words: 4) }
            descend = false
        case "popup", "menu button":
            value = text(4)
            if label.isEmpty { label = text(11) ?? "" }
        case "slider", "stepper", "progress":
            value = (v[4] as? NSNumber).map { "\($0)" } ?? text(4)
        case "button", "link", "menu item", "disclosure":
            if label.isEmpty { label = gather(children, words: 6) }
            if label.isEmpty { label = text(11) ?? text(4) ?? "" }
            if role == "disclosure", let n = v[4] as? NSNumber { flags.append(n.boolValue ? "open" : "closed") }
            descend = role == "menu item" // open submenu
        case "row":
            // A list row reads as one line; its text isn't repeated, its buttons and fields are.
            // Cells are separated; the pieces of one cell (text, links) run together.
            label = children.map { gather([$0], words: 24, separator: " ") }.filter { !$0.isEmpty }.joined(separator: " · ")
        case "page":
            value = nil
            descend = true
        case "image":
            descend = false
        default: break
        }
        if (v[7] as? NSNumber)?.boolValue == false, role.map(Self.interactive.contains) == true { flags.append("disabled") }
        if (v[8] as? NSNumber)?.boolValue == true, !flags.contains("selected") { flags.append("selected") }
        if let f = w.focused, CFEqual(f, e) { flags.append("focused") }

        if let role, sized || isMenu || (w.whole && frame != .zero) {
            var emit = Self.interactive.contains(role) || (!label.isEmpty && role != "group")
            if role == "cell" { emit = false }
            // A labelled group counts when it can be pressed (web apps build buttons out of these).
            if role == "group", !label.isEmpty, label.count < 120 { emit = e.actions.contains(kAXPressAction) }
            if role == "text", label.count < 2, !label.contains(where: { $0.isLetter || $0.isNumber }) { emit = false }
            if role == "menu item", label.isEmpty { emit = false } // separator
            if emit, let f = w.find { emit = (label + " " + (value ?? "")).lowercased().contains(f) }
            if emit {
                let ref = remember(e, pid: s.pid, role: role, label: label, secure: secure)
                s.items.append(OutlineItem(ref: ref, role: role, label: label, value: value, flags: flags))
            }
        }
        guard descend else { return }
        let next = (v[12] as? [AXUIElement]).flatMap { $0.isEmpty || w.whole ? nil : $0 } ?? children
        for c in next {
            if role == "row" { visitRow(c, clip: inner, depth: depth + 1, &w, &s) } else { visit(c, clip: inner, depth: depth + 1, &w, &s) }
        }
    }

    /// Inside a row only the controls are listed; the row's own line already has the text.
    private func visitRow(_ e: AXUIElement, clip: CGRect?, depth: Int, _ w: inout Walk, _ s: inout Snapshot) {
        if depth > 60 || w.truncated { return }
        let r = e.string(kAXRoleAttribute) ?? ""
        if r == kAXStaticTextRole || r == kAXImageRole { return }
        if let role = Self.roles[r], Self.interactive.contains(role) {
            if role == "field", !(e.string(kAXSubroleAttribute) == kAXSecureTextFieldSubrole), isReadOnly(e) { return } // names shown as fields
            visit(e, clip: clip, depth: depth, &w, &s)
            return
        }
        for c in e.elements(kAXChildrenAttribute) { visitRow(c, clip: clip, depth: depth + 1, &w, &s) }
    }

    private func isReadOnly(_ e: AXUIElement) -> Bool {
        var ok = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(e, kAXValueAttribute as CFString, &ok) != .success || !ok.boolValue
    }

    /// The text inside an element that has none of its own.
    private func gather(_ children: [AXUIElement], words: Int, separator: String = " · ") -> String {
        var parts: [String] = []
        var budget = 60
        var icons: [String] = [] // picture names, used only when there is no text at all
        func go(_ e: AXUIElement, _ depth: Int) {
            budget -= 1
            guard depth < 8, budget > 0, parts.count < words else { return }
            let v = e.batch([kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXChildrenAttribute, kAXSubroleAttribute])
            if v[5] as? String == kAXSecureTextFieldSubrole { return }
            let role = v[0] as? String ?? ""
            let own = role == kAXStaticTextRole || role == kAXTextFieldRole ? (v[3] as? String ?? v[1] as? String) : (v[1] as? String ?? v[2] as? String)
            if let t = own?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty, parts.last != t {
                if role == kAXImageRole || role == kAXButtonRole { icons.append(t) } else { parts.append(t) }
            }
            let named = (role == "AXLink" || role == kAXButtonRole) && own?.isEmpty == false // its text is its name
            if role != kAXStaticTextRole, !named { for c in (v[4] as? [AXUIElement]) ?? [] { go(c, depth + 1) } }
        }
        for c in children { go(c, 0) }
        return (parts.isEmpty ? Array(icons.prefix(2)) : parts).joined(separator: separator)
    }

    private func remember(_ e: AXUIElement, pid: pid_t, role: String, label: String, secure: Bool) -> Int {
        let k = ElementKey(element: e)
        let ref = refs[k] ?? nextRef
        if refs[k] == nil { refs[k] = ref; nextRef += 1 }
        controls[ref] = Control(element: e, pid: pid, role: role, label: label, secure: secure)
        return ref
    }

    // MARK: single lookups

    /// The control at a screen point: what a click there would hit.
    func hit(_ p: CGPoint) -> (pid: pid_t, role: String, label: String, secure: Bool)? {
        var e: AXUIElement?
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 1)
        guard AXUIElementCopyElementAtPosition(system, Float(p.x), Float(p.y), &e) == .success, let e else { return nil }
        let pid = e.pid
        // Text and icons inside a button: the button is what gets clicked.
        var cur: AXUIElement? = e
        for _ in 0..<5 {
            guard let c = cur, let r = c.string(kAXRoleAttribute) else { break }
            if let role = Self.roles[r], Self.interactive.contains(role) {
                let own = [c.string(kAXTitleAttribute), c.string(kAXDescriptionAttribute)].compactMap { $0 }.first { !$0.isEmpty }
                return (pid, role, own ?? gather(c.elements(kAXChildrenAttribute), words: 6), c.string(kAXSubroleAttribute) == kAXSecureTextFieldSubrole)
            }
            cur = c.element(kAXParentAttribute)
        }
        let own = [e.string(kAXTitleAttribute), e.string(kAXDescriptionAttribute), e.string(kAXValueAttribute)].compactMap { $0 }.first { !$0.isEmpty } ?? ""
        return (pid, Self.roles[e.string(kAXRoleAttribute) ?? ""] ?? "area", own, false)
    }

    func focus(of pid: pid_t) -> (label: String, secure: Bool, selected: String?) {
        guard let f = appElement(pid).element(kAXFocusedUIElementAttribute) else { return ("", false, nil) }
        let label = [f.string(kAXTitleAttribute), f.string(kAXDescriptionAttribute), f.string(kAXPlaceholderValueAttribute)].compactMap { $0 }.first { !$0.isEmpty } ?? ""
        let secure = f.string(kAXSubroleAttribute) == kAXSecureTextFieldSubrole
        return (label, secure, secure ? nil : f.string(kAXSelectedTextAttribute))
    }

    /// What the field in use holds and how much of it is selected. Nil when it doesn't say, and for passwords.
    func field(of pid: pid_t) -> (value: String, selected: Int)? {
        guard let f = appElement(pid).element(kAXFocusedUIElementAttribute), f.string(kAXSubroleAttribute) != kAXSecureTextFieldSubrole, let v = f.string(kAXValueAttribute) else { return nil }
        return (v, (f.string(kAXSelectedTextAttribute) ?? "").utf16.count)
    }

    // MARK: menu bar

    func menuItem(_ pid: pid_t, path: [String]) throws -> (element: AXUIElement, title: String) {
        guard let bar = appElement(pid).element(kAXMenuBarAttribute) else { throw SuitError("this app has no menu bar") }
        var level = bar.elements(kAXChildrenAttribute)
        var found: AXUIElement?
        var title = ""
        for (i, want) in path.enumerated() {
            let titles = level.map { $0.string(kAXTitleAttribute) ?? "" }
            guard let n = Self.match(want, in: titles) else {
                throw SuitError("no menu item \"\(want)\"\(i > 0 ? " under \(path[..<i].joined(separator: " > "))" : ""). There is: " + titles.filter { !$0.isEmpty }.prefix(40).joined(separator: ", "))
            }
            found = level[n]
            title = titles[n]
            if i < path.count - 1 { level = level[n].elements(kAXChildrenAttribute).first?.elements(kAXChildrenAttribute) ?? [] }
        }
        guard let f = found else { throw SuitError("path is empty") }
        return (f, title)
    }

    /// The items of the menu that is open right now: under the popup itself, or floating off the app or window.
    func openMenuItems(_ pid: pid_t, near popup: AXUIElement) -> [(element: AXUIElement, title: String)] {
        var found: [(AXUIElement, String)] = []
        func go(_ e: AXUIElement, _ depth: Int) {
            guard depth < 6 else { return }
            for c in e.elements(kAXChildrenAttribute) {
                let r = c.string(kAXRoleAttribute)
                if r == kAXMenuItemRole { // web pages keep the name in the value
                    if let t = [c.string(kAXTitleAttribute), c.string(kAXValueAttribute), c.string(kAXDescriptionAttribute)].compactMap({ $0 }).first(where: { !$0.isEmpty }) { found.append((c, t)) }
                }
                else if r == kAXMenuRole || r == kAXGroupRole || r == kAXScrollAreaRole || r == kAXListRole { go(c, depth + 1) }
            }
        }
        let app = appElement(pid)
        for c in app.elements(kAXChildrenAttribute) where c.string(kAXRoleAttribute) == kAXMenuRole { go(c, 0) }
        if found.isEmpty, let f = app.element(kAXFocusedUIElementAttribute) {
            let r = f.string(kAXRoleAttribute)
            if r == kAXMenuRole { go(f, 0) } else if r == kAXMenuItemRole, let m = f.element(kAXParentAttribute) { go(m, 0) }
        }
        if found.isEmpty { go(popup, 0) }
        return found
    }

    func menuList(_ pid: pid_t, menu: String) throws -> String {
        let top = try menuItem(pid, path: [menu])
        let items = top.element.elements(kAXChildrenAttribute).first?.elements(kAXChildrenAttribute) ?? []
        return "\(top.title) menu:\n" + items.compactMap { i -> String? in
            guard let t = i.string(kAXTitleAttribute), !t.isEmpty else { return nil }
            let sub = i.elements(kAXChildrenAttribute).first?.elements(kAXChildrenAttribute).compactMap { $0.string(kAXTitleAttribute) }.filter { !$0.isEmpty } ?? []
            return "- \(t)" + (i.bool(kAXEnabledAttribute) == false ? " (disabled)" : "") + (sub.isEmpty ? "" : " > " + sub.prefix(25).joined(separator: ", "))
        }.joined(separator: "\n")
    }

    static func match(_ want: String, in titles: [String]) -> Int? {
        func norm(_ s: String) -> String { s.lowercased().replacingOccurrences(of: "…", with: "").replacingOccurrences(of: "...", with: "").trimmingCharacters(in: .whitespaces) }
        let w = norm(want)
        guard !w.isEmpty else { return nil }
        return titles.firstIndex { norm($0) == w } ?? titles.firstIndex { norm($0).hasPrefix(w) }
    }
}
