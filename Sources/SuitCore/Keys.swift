import Foundation

/// "cmd+shift+s" → a virtual key code and modifiers (US ANSI layout).
public struct KeyCombo: Equatable, Sendable {
    public var code: UInt16
    public var name: String
    public var cmd = false, shift = false, option = false, control = false

    public init(_ text: String) throws {
        var parts = text.lowercased().split(separator: "+", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        if text.hasSuffix("+") { parts = parts.filter { !$0.isEmpty } + ["plus"] } // "cmd++"
        var key: String?
        for p in parts {
            switch p {
            case "cmd", "command", "⌘", "meta", "super": cmd = true
            case "shift", "⇧": shift = true
            case "opt", "option", "alt", "⌥": option = true
            case "ctrl", "control", "⌃": control = true
            default:
                if key != nil { throw SuitError("\"\(text)\" has more than one key; send one combo per step, e.g. cmd+s") }
                key = p
            }
        }
        guard var k = key, !k.isEmpty else { throw SuitError("\"\(text)\" has no key; use names like return, tab, esc, down, cmd+s") }
        k = Self.aliases[k] ?? k
        if k == "plus" { k = "="; shift = true }
        guard let c = Self.codes[k] else { throw SuitError("unknown key \"\(k)\"; use a letter, digit, or return, tab, space, delete, esc, up, down, left, right, home, end, pageup, pagedown, f1-f12") }
        code = c
        name = k
    }

    public var display: String {
        (control ? "⌃" : "") + (option ? "⌥" : "") + (shift ? "⇧" : "") + (cmd ? "⌘" : "") + (name.count == 1 ? name.uppercased() : name.capitalized)
    }

    public var isReturn: Bool { name == "return" }
    public var isDelete: Bool { name == "delete" || name == "forwarddelete" }

    /// The key that types this character without Shift, if there is one.
    public static func plainCode(_ c: Character) -> UInt16? { codes[String(c)] }

    static let aliases = ["enter": "return", "escape": "esc", "backspace": "delete", "del": "delete", "arrowup": "up", "arrowdown": "down",
                          "arrowleft": "left", "arrowright": "right", "spacebar": "space", "page_up": "pageup", "page_down": "pagedown", "minus": "-", "comma": ","]

    static let codes: [String: UInt16] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
        "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33,
        "i": 34, "p": 35, "return": 36, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "tab": 48,
        "space": 49, "`": 50, "delete": 51, "esc": 53, "f5": 96, "f6": 97, "f7": 98, "f3": 99, "f8": 100, "f9": 101, "f11": 103, "f10": 109,
        "f12": 111, "home": 115, "pageup": 116, "forwarddelete": 117, "f4": 118, "end": 119, "f2": 120, "pagedown": 121, "f1": 122,
        "left": 123, "right": 124, "down": 125, "up": 126,
    ]
}
