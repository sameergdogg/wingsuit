import Foundation

/// A plain message error, shown to the user or returned to Claude as a tool error.
public struct SuitError: Error, CustomStringConvertible, Sendable {
    public var description: String
    public init(_ d: String) { description = d }
}

public enum Paths {
    public static var home: URL { FileManager.default.homeDirectoryForCurrentUser }

    public static var supportDir: URL { privateDir("Library/Application Support/Wingsuit") }

    /// Debug builds use their own socket, so a test run never talks to the installed app.
    public static var socket: String {
        #if DEBUG
        return supportDir.appendingPathComponent("debug.sock").path
        #else
        return supportDir.appendingPathComponent("suit.sock").path
        #endif
    }

    /// Where the `wingsuit` helper connects for agents the app didn't start.
    public static var agentSocket: String {
        #if DEBUG
        return supportDir.appendingPathComponent("debug-agents.sock").path
        #else
        return supportDir.appendingPathComponent("agents.sock").path
        #endif
    }

    /// Working directory of the `claude` session: empty, so no project CLAUDE.md is picked up.
    public static var sessionDir: URL { privateDir("Library/Application Support/Wingsuit/session") }

    static func privateDir(_ path: String) -> URL {
        let u = home.appendingPathComponent(path)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return u
    }
}

public enum Typed {
    /// Whether a field holding `value` got all of `text`. Only letters and digits count: fields add $, commas and spaces.
    public static func landed(_ text: String, in value: String) -> Bool {
        func bare(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }
        let want = bare(text)
        return want.isEmpty ? value.contains(text) : bare(value).contains(want)
    }
}

/// Stage Manager keeps the windows you aren't using in a strip at the side. The window list then gives the size of the
/// little thumbnail, while Accessibility still gives the window's own size.
public enum Parked: Equatable {
    case no, moving, yes

    /// `moving` is a window on its way out of the strip: a picture taken now would be too small, and clicks would miss.
    public static func state(shown: (width: Double, height: Double), real: (width: Double, height: Double)) -> Parked {
        guard shown.width > 0, shown.height > 0, real.width > 0, real.height > 0 else { return .no }
        let share = max(shown.width / real.width, shown.height / real.height)
        return share < 0.6 ? .yes : share < 0.99 ? .moving : .no
    }
}

/// Screenshot sizing. Coordinates Claude gives back are pixels of the image it was sent, so the image
/// must be small enough that the API never resizes it (standard tier: 1568 px edge, 1568 visual tokens).
public enum ShotSize {
    public static func fit(width: Double, height: Double, maxEdge: Double = 1568, maxTokens: Double = 1568) -> (width: Int, height: Int) {
        func fits(_ w: Double, _ h: Double) -> Bool {
            let a = (w / 28).rounded(.up), b = (h / 28).rounded(.up)
            return a * 28 <= maxEdge && b * 28 <= maxEdge && a * b <= maxTokens
        }
        guard width >= 1, height >= 1 else { return (1, 1) }
        var scale = 1.0
        while !fits((width * scale).rounded(.down), (height * scale).rounded(.down)) { scale *= 0.98 }
        return (max(1, Int(width * scale)), max(1, Int(height * scale)))
    }
}
