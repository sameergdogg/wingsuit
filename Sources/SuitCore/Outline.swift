import Foundation

/// One line of the screen as Claude sees it: `[12] button "Send" (disabled)`.
public struct OutlineItem: Equatable, Sendable {
    public var ref: Int
    public var role: String
    public var label: String
    public var value: String?
    public var flags: [String]

    public init(ref: Int, role: String, label: String, value: String? = nil, flags: [String] = []) {
        self.ref = ref
        self.role = role
        self.label = label
        self.value = value
        self.flags = flags
    }

    public var line: String {
        var s = "[\(ref)] \(role)"
        if !label.isEmpty { s += " \"\(Self.clean(label, 220))\"" }
        if let v = value, !v.isEmpty { s += " = \"\(Self.clean(v, role == "text area" ? 1200 : 240))\"" }
        if !flags.isEmpty { s += " (\(flags.joined(separator: ", ")))" }
        return s
    }

    /// One line, trimmed, with quotes that can't end the field early.
    public static func clean(_ s: String, _ limit: Int) -> String {
        let flat = s.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "⏎").replacingOccurrences(of: "\"", with: "'")
            .replacingOccurrences(of: "\u{fffc}", with: "").trimmingCharacters(in: .whitespaces)
        return flat.count > limit ? String(flat.prefix(limit)) + "…" : flat
    }
}

public enum Outline {
    /// A whole page as text to read: links and pieces of a paragraph run together, headings and rows on
    /// their own lines, and only the controls keep a ref. A long article fits, where one line per piece wouldn't.
    public static func prose(_ items: [OutlineItem], limit: Int = 90_000) -> (text: String, cut: Bool) {
        var out = "", row = ""
        for i in items {
            let label = OutlineItem.clean(i.label, 4000)
            switch i.role {
            case "text", "link":
                if label.isEmpty || (i.role == "link" && row.contains(label)) { continue }
                let glued = out.isEmpty || out.hasSuffix("\n") || out.hasSuffix("(") || label.first.map { ".,;:)!?’'".contains($0) } == true
                out += (glued ? "" : " ") + label
            case "heading": out += "\n\n# \(label)\n"
            case "row": out += "\n\(label)\n"
            case "image", "page": continue
            default: out += (out.hasSuffix("\n") ? "" : "\n") + i.line + "\n"
            }
            if i.role == "row" { row = label } else if i.role != "link" { row = "" }
            if out.count > limit { return (String(out.prefix(limit)), true) }
        }
        return (out.trimmingCharacters(in: .whitespacesAndNewlines), false)
    }

    /// What changed between two outlines, or nil when so much did that the whole screen reads better.
    public static func changes(from old: [OutlineItem], to new: [OutlineItem]) -> String? {
        if old == new { return "Nothing on screen changed." }
        guard !old.isEmpty else { return nil }
        let before = Dictionary(old.map { ($0.ref, $0) }, uniquingKeysWith: { $1 })
        let after = Set(new.map(\.ref))
        let changed = new.filter { before[$0.ref] != $0 }
        let gone = old.filter { !after.contains($0.ref) }
        if changed.isEmpty && gone.isEmpty { return "Nothing on screen changed." } // only the order did
        if changed.count + gone.count > max(12, new.count / 2) { return nil }
        var lines = changed.map { (before[$0.ref] == nil ? "+ " : "~ ") + $0.line }
        if !gone.isEmpty {
            lines.append("- gone: " + gone.prefix(12).map { "[\($0.ref)] \($0.role)" + ($0.label.isEmpty ? "" : " \"\(OutlineItem.clean($0.label, 40))\"") }.joined(separator: ", ") + (gone.count > 12 ? " and \(gone.count - 12) more" : ""))
        }
        return "Changed (+ new, ~ updated):\n" + lines.joined(separator: "\n")
    }
}
