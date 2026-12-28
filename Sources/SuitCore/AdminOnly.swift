import Foundation

/// Files that decide who may say yes. An agent works as the user, so a file the user can change is one an agent
/// can change: these have to be out of its reach, and so does every folder above them.
public enum AdminOnly {
    /// Why this file can't be trusted, or nil if only an administrator (or another account) can change it.
    public static func problem(_ path: String) -> String? {
        let parts = path.components(separatedBy: "/").dropFirst()
        guard path.hasPrefix("/"), !parts.contains(where: { ["", ".", ".."].contains($0) }) else { return "“\(path)” isn't a full, plain path" }
        var at = "", all = ["/"]
        for p in parts {
            at += "/" + p
            all.append(at)
        }
        for p in all {
            var s = stat()
            guard lstat(p, &s) == 0 else { return errno == ENOENT ? "\(p) doesn't exist" : "\(p) can't be checked" }
            // A link could be somebody's own, or lead to a place that is.
            guard s.st_mode & S_IFMT == (p == path ? S_IFREG : S_IFDIR) else { return "\(p) isn't a plain \(p == path ? "file" : "folder")" }
            if s.st_uid == geteuid() { return "\(p) belongs to the user Wingsuit runs as" }
            if s.st_mode & S_IWOTH != 0 { return "everyone can change \(p)" }
            if canChange(p) { return "the user Wingsuit runs as can change \(p)" }
        }
        return nil
    }

    /// Settings from such a file. `anyOwner` names the variable that skips the ownership rule in debug builds.
    static func read(_ path: String, anyOwner: String) throws -> JSON {
        var why = problem(path)
        #if DEBUG
        if ProcessInfo.processInfo.environment[anyOwner] == "1" { why = nil }
        #endif
        if let why { throw SuitError(why) }
        guard let f = FileHandle(forReadingAtPath: path), let d = try? f.read(upToCount: 65536), let j = try? JSON.parse(d) else { throw SuitError("\(path) can't be read") }
        return j
    }

    /// Asks the system, which also knows about groups and access lists: write or add, delete, delete what is inside,
    /// change its permissions, take it over. Each on its own, because asking for several at once means all of them.
    static func canChange(_ path: String) -> Bool {
        [W_OK, _WRITE_OK, _APPEND_OK, _DELETE_OK, _RMFILE_OK, _WPERM_OK, _CHOWN_OK].contains { access(path, $0) == 0 }
    }
}

/// Whether agents have to ask on this Mac. They do, unless an administrator wrote otherwise: the menu's own settings are
/// in the user's reach, so an agent could turn its questions off there.
public enum AgentTrust: Equatable, Sendable {
    case asks, trusted
    /// The file is there but can't be trusted or understood, so agents ask.
    case ignored(String)

    public static let settings = "/Library/Application Support/Wingsuit/agents.json"

    /// Read again for every step, so taking the file away works at once.
    public static func setup() -> AgentTrust {
        var path = settings
        #if DEBUG
        path = ProcessInfo.processInfo.environment["WINGSUIT_AGENTS"] ?? path
        #endif
        return setup(path)
    }

    static func setup(_ path: String) -> AgentTrust {
        var s = stat()
        if lstat(path, &s) != 0, errno == ENOENT { return .asks }
        do {
            guard try AdminOnly.read(path, anyOwner: "WINGSUIT_AGENTS_ANY_OWNER")["ask"]?.string == "never" else { throw SuitError("it has to say { \"ask\": \"never\" }") }
            return .trusted
        } catch { return .ignored("\(error)") }
    }
}
