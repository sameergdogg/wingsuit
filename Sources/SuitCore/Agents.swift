import Foundation
import Security

/// Who is asking to use the Mac through Wingsuit: the program that started the `wingsuit` helper, told
/// apart by its code signature. A name alone would prove nothing, because any program can pick its name.
public struct AgentIdentity: Sendable, Equatable {
    public var name: String
    /// "TEAMID:bundle.identifier", or empty when it isn't signed by a known developer.
    public var key: String
    /// The process that stands for it. Everything it starts shares its permission and ends with it.
    public var pid: pid_t
    /// Whether "Always" makes sense. Not for a terminal or an interpreter: that would let in whatever they run.
    public var canRemember: Bool

    public init(name: String, key: String, pid: pid_t, canRemember: Bool) {
        self.name = name
        self.key = key
        self.pid = pid
        self.canRemember = canRemember
    }
}

public struct Ancestor: Sendable, Equatable {
    public var pid: pid_t
    public var path: String
    public var team: String?
    public var identifier: String?
    public init(pid: pid_t, path: String, team: String? = nil, identifier: String? = nil) {
        self.pid = pid
        self.path = path
        self.team = team
        self.identifier = identifier
    }
    var file: String { (path as NSString).lastPathComponent }
}

public enum Agents {
    static let known: [String: String] = [
        "Q6L2SF6YDW:com.anthropic.claude-code": "Claude Code",
        "Q6L2SF6YDW:com.anthropic.claudefordesktop": "Claude",
        "5NZ4Q7NXJ4:opencode": "OpenCode",
    ]
    static let shells: Set<String> = ["sh", "bash", "zsh", "dash", "fish", "env", "login", "sudo", "xargs", "timeout", "time", "nohup", "script", "wingsuit", "wingsuit-mcp"]
    static let runners = ["node", "python", "ruby", "perl", "bun", "deno", "osascript", "java", "npm", "npx", "uv", "tmux", "screen"]

    /// Picks who to name from the processes above the helper, nearest first. A known agent anywhere up the
    /// chain wins, since it is the one the user talks to; otherwise the nearest program that isn't a shell.
    public static func identify(_ chain: [Ancestor]) -> AgentIdentity? {
        for a in chain {
            if let t = a.team, let i = a.identifier, let n = known["\(t):\(i)"] { return AgentIdentity(name: n, key: "\(t):\(i)", pid: a.pid, canRemember: true) }
        }
        guard let a = chain.first(where: { !shells.contains($0.file.lowercased()) }) ?? chain.first else { return nil }
        let file = a.file.lowercased()
        let name = a.path.components(separatedBy: "/").last { $0.hasSuffix(".app") }.map { String($0.dropLast(4)) } ?? a.file
        let open = runners.contains { file.hasPrefix($0) } || Risk.isTerminal(AppFacts(name: name, bundleID: a.identifier ?? "")) || shells.contains(file)
        guard let t = a.team, let i = a.identifier else { return AgentIdentity(name: name, key: "", pid: a.pid, canRemember: false) }
        return AgentIdentity(name: name, key: "\(t):\(i)", pid: a.pid, canRemember: !open)
    }

    /// The processes above `pid`, nearest first, each with its checked signature.
    public static func ancestors(of pid: pid_t) -> [Ancestor] {
        var out: [Ancestor] = [], p = parent(pid)
        while let q = p, q > 1, out.count < 16 {
            let sig = signature(attributes: [kSecGuestAttributePid: q] as CFDictionary)
            out.append(Ancestor(pid: q, path: path(q), team: sig?.team, identifier: sig?.identifier))
            p = parent(q)
        }
        return out
    }

    static func parent(_ pid: pid_t) -> pid_t? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return pid_t(info.pbi_ppid)
    }

    static func path(_ pid: pid_t) -> String {
        var buf = [CChar](repeating: 0, count: 4096)
        let n = Int(proc_pidpath(pid, &buf, UInt32(buf.count)))
        return n > 0 ? String(decoding: buf.prefix(n).map { UInt8(bitPattern: $0) }, as: UTF8.self) : "?"
    }

    /// Team and identifier of a running process, only if its signature is intact and chains to Apple.
    static func signature(attributes: CFDictionary) -> (team: String, identifier: String)? {
        var code: SecCode?, stat: SecStaticCode?, req: SecRequirement?, info: CFDictionary?
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code,
            SecRequirementCreateWithString("anchor apple generic" as CFString, [], &req) == errSecSuccess,
            SecCodeCheckValidity(code, [], req) == errSecSuccess,
            SecCodeCopyStaticCode(code, [], &stat) == errSecSuccess, let stat,
            SecCodeCopySigningInformation(stat, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
            let d = info as? [String: Any], let team = d[kSecCodeInfoTeamIdentifier as String] as? String, let id = d[kSecCodeInfoIdentifier as String] as? String
        else { return nil }
        return (team, id)
    }
}

extension LineSocket {
    public var peerPid: pid_t? {
        var pid: pid_t = 0
        var len = socklen_t(MemoryLayout<pid_t>.size)
        return getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &len) == 0 ? pid : nil
    }

    /// True when the other end is Wingsuit's own helper with its signature intact. The audit token names
    /// that exact process, so a reused pid can't stand in for it.
    public func peerIsHelper(team: String) -> Bool {
        var token = audit_token_t()
        var len = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &len) == 0 else { return false }
        let data = withUnsafeBytes(of: &token) { Data($0) }
        guard let s = Agents.signature(attributes: [kSecGuestAttributeAudit: data] as CFDictionary) else { return false }
        return s.team == team && s.identifier == "wingsuit-mcp"
    }
}
