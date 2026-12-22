import AppKit
import SuitCore

/// macOS's own Open and Save dialogs, which every app shares. One step here replaces the ten it takes by hand:
/// Go to Folder, type, wait, find the rows, select them, confirm.
struct FilePanel {
    let window: AXUIElement
    let saving: Bool

    static func find(_ app: AXUIElement) -> FilePanel? {
        let front = [app.element(kAXFocusedWindowAttribute)].compactMap { $0 } + app.elements(kAXWindowsAttribute)
        for w in front {
            for e in [w] + w.elements(kAXChildrenAttribute).filter({ $0.string(kAXRoleAttribute) == kAXSheetRole }) {
                switch e.string(kAXIdentifierAttribute) {
                case "open-panel": return FilePanel(window: e, saving: false)
                case "save-panel": return FilePanel(window: e, saving: true)
                default: continue
                }
            }
        }
        return nil
    }

    func first(where test: (AXUIElement) -> Bool, in e: AXUIElement? = nil, depth: Int = 0) -> AXUIElement? {
        for c in (e ?? window).elements(kAXChildrenAttribute) {
            if test(c) { return c }
            if depth < 14, let f = first(where: test, in: c, depth: depth + 1) { return f }
        }
        return nil
    }

    var confirmButton: AXUIElement? { window.element(kAXDefaultButtonAttribute) ?? first { $0.string(kAXIdentifierAttribute) == "OKButton" } }
    var nameField: AXUIElement? { first { $0.string(kAXIdentifierAttribute) == "saveAsNameTextField" } }
    /// Go to Folder's own box, which slides over the dialog.
    var goToField: AXUIElement? {
        first { $0.string(kAXRoleAttribute) == kAXSheetRole }.flatMap { sheet in first(where: { $0.string(kAXRoleAttribute) == kAXTextFieldRole }, in: sheet) }
    }

    /// The file rows whose names are wanted, and the list they are in.
    func rows(named want: Set<String>) -> (list: AXUIElement, rows: [String: AXUIElement])? {
        guard let list = first(where: { e in
            let r = e.string(kAXRoleAttribute)
            return (r == kAXOutlineRole || r == kAXTableRole || r == kAXListRole) && ["ListView", "IconView", "ColumnView"].contains(e.string(kAXIdentifierAttribute) ?? "")
        }) else { return nil }
        var found: [String: AXUIElement] = [:]
        func name(_ e: AXUIElement, _ depth: Int) -> String? {
            for k in [kAXFilenameAttribute, kAXValueAttribute, kAXTitleAttribute] { if let s = e.string(k as String), want.contains(s) { return s } }
            if depth < 4 { for c in e.elements(kAXChildrenAttribute) { if let s = name(c, depth + 1) { return s } } }
            return nil
        }
        let rows = list.elements(kAXRowsAttribute).isEmpty ? list.elements(kAXChildrenAttribute) : list.elements(kAXRowsAttribute)
        for r in rows where found.count < want.count { if let n = name(r, 0) { found[n] = r } }
        return (list, found)
    }
}
