import Foundation

/// What Wingsuit was asked, each step it took, what failed and how long it took: one JSON line per event,
/// one file a day, kept 30 days on this Mac. What is in windows and what gets typed are left out.
public enum RunLog {
    public static var dir: URL { Paths.privateDir("Library/Application Support/Wingsuit/logs") }
    private static let queue = DispatchQueue(label: "wingsuit.runlog")

    public static func file(_ day: Date = Date()) -> URL { dir.appendingPathComponent(day.formatted(.iso8601.year().month().day()) + ".jsonl") }

    public static func write(_ event: String, _ fields: [String: JSON]) {
        var f = fields
        f["ev"] = .string(event)
        f["t"] = .string(Date().formatted(.iso8601))
        let line = Data((JSON.object(f).encoded() + "\n").utf8)
        queue.async {
            let u = file()
            if let h = try? FileHandle(forWritingTo: u) {
                h.seekToEndOfFile()
                h.write(line)
                try? h.close()
            } else {
                FileManager.default.createFile(atPath: u.path, contents: line, attributes: [.posixPermissions: 0o600])
                prune()
            }
        }
    }

    private static func prune() {
        let old = file(Date().addingTimeInterval(-30 * 86400)).lastPathComponent
        for f in (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [] where f.hasSuffix(".jsonl") && f < old {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(f))
        }
    }

    /// A call's arguments without what was typed, and without the data part of a web address.
    public static func redact(_ args: JSON) -> JSON {
        guard case .object(var o) = args else { return args }
        for (k, v) in o {
            switch (k, v) {
            case ("text", .string(let s)) where o["do"]?.string != "pick": o[k] = .string("<\(s.count) characters>")
            case ("target", .string(let s)): o[k] = .string(s.contains("?") ? String(s.prefix { $0 != "?" }) + "?…" : s)
            case (_, .array(let a)): o[k] = .array(a.map(redact))
            case (_, .object): o[k] = redact(v)
            default: break
            }
        }
        return .object(o)
    }

    /// The numbered "what I did" lines at the top of a reply. The window listing under them is not kept.
    public static func steps(in reply: String) -> [String] {
        reply.split(separator: "\n", omittingEmptySubsequences: false).prefix { l in
            let n = l.prefix { $0.isNumber }
            return !n.isEmpty && l.dropFirst(n.count).hasPrefix(". ")
        }.map { String($0.prefix(400)) }
    }

    // MARK: reading it back

    public static func read(days: Int) -> [JSON] {
        (0..<max(1, days)).reversed().flatMap { d -> [JSON] in
            let text = (try? String(contentsOf: file(Date().addingTimeInterval(Double(-d) * 86400)), encoding: .utf8)) ?? ""
            return text.split(separator: "\n").compactMap { try? JSON.parse(String($0)) }
        }
    }

    /// What went wrong and where the time went, most frequent first.
    public static func summary(_ events: [JSON]) -> String {
        let calls = events.filter { $0["ev"]?.string == "call" }, ends = events.filter { $0["ev"]?.string == "end" }
        guard events.contains(where: { ["call", "end", "card"].contains($0["ev"]?.string ?? "") }) else { return "No runs logged yet." }
        var out: [String] = []
        let ok = ends.filter { $0["ok"]?.bool == true }.count
        out.append("\(ends.count) requests, \(ok) finished normally. $\(String(format: "%.4f", ends.reduce(0) { $0 + ($1["cost"]?.double ?? 0) })) at API prices.")
        out.append("\nTool        calls  failed  median  slowest")
        for (tool, c) in Dictionary(grouping: calls, by: { $0["tool"]?.string ?? "?" }).sorted(by: { $0.value.count > $1.value.count }) {
            let ms = c.compactMap { $0["ms"]?.double }.sorted()
            let bad = c.filter { !failures(in: $0).isEmpty }.count
            func s(_ v: Double) -> String { String(format: "%.1f s", v / 1000) }
            out.append(tool.padding(toLength: 12, withPad: " ", startingAt: 0) + String(format: "%5d  %6d", c.count, bad) + "  \(s(ms.isEmpty ? 0 : ms[ms.count / 2]))   \(s(ms.last ?? 0))")
        }
        let asked = events.filter { $0["ev"]?.string == "card" }
        let cards = Dictionary(grouping: asked, by: { $0["answer"]?.string.flatMap(Answer.init) ?? .no }).mapValues(\.count)
        if !cards.isEmpty {
            let names: [(Answer, String)] = [(.yes, "allowed once"), (.always, "allowed always"), (.no, "declined"), (.silence, "unanswered"), (.locked, "with the screen locked")]
            out.append("\nCards shown: " + names.compactMap { a, n in cards[a].map { "\($0) \(n)" } }.joined(separator: ", "))
            let phone = asked.filter { $0["by"]?.string == "phone" }.count
            if phone > 0 { out.append("Answered on the phone: \(phone)") }
            for (why, c) in Dictionary(grouping: asked.compactMap { $0["phone"]?.string }, by: { $0 }).sorted(by: { $0.key < $1.key }) { out.append("No answer from the phone, \(c.count)×: \(why)") }
        }
        let bad = calls.flatMap { c in failures(in: c).map { "\(c["app"]?.string ?? "?"): \(general($0))" } }
        if !bad.isEmpty {
            out.append("\nFailures")
            for (m, n) in Dictionary(grouping: bad, by: { $0 }).mapValues(\.count).sorted(by: { ($1.value, $0.key) < ($0.value, $1.key) }).prefix(15) { out.append("\(n)×  \(m)") }
        }
        return out.joined(separator: "\n")
    }

    static func failures(in call: JSON) -> [String] {
        let steps = (call["steps"]?.array ?? []).compactMap(\.string).filter { $0.contains("FAILED:") }.map { String($0[$0.range(of: "FAILED: ")!.upperBound...]) }
        return steps.isEmpty ? [call["error"]?.string].compactMap { $0 } : steps
    }

    /// The same failure on different controls counts as one.
    static func general(_ s: String) -> String {
        var t = s.replacingOccurrences(of: #"\[\d+\]"#, with: "[n]", options: .regularExpression)
        t = t.replacingOccurrences(of: #" The \d+ later steps were not run\."#, with: "", options: .regularExpression)
        return String(t.prefix(160))
    }
}
