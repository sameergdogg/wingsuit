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

    /// Asks the system, which also knows about groups and access lists: write or add, delete, delete what is inside,
    /// change its permissions, take it over. Each on its own, because asking for several at once means all of them.
    static func canChange(_ path: String) -> Bool {
        [W_OK, _WRITE_OK, _APPEND_OK, _DELETE_OK, _RMFILE_OK, _WPERM_OK, _CHOWN_OK].contains { access(path, $0) == 0 }
    }
}
