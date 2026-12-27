import Foundation
import SuitCore

/// One long-lived headless Claude Code session (`claude -p` with stream-json in and out), on the
/// user's own Claude Code login, so there is no API key. Built-in tools are off; the only tools are
/// Wingsuit's, through `wingsuit-mcp`.
@MainActor
final class ClaudeSession {
    enum Event {
        case ready(mcpProblems: [String])
        case messageStart
        case text(String)
        case toolStarted(name: String, input: JSON)
        case toolFinished(name: String, isError: Bool)
        case turnDone(isError: Bool, result: String?)
        case exited(String)
    }

    /// Haiku is the cheapest Claude model and fast enough to feel live.
    static let models = [("Haiku 5.5 (cheapest, fastest)", "claude-haiku-5-5"), ("Sonnet 5.6 (for harder tasks)", "claude-sonnet-5-6"), ("Opus 5.6 (smartest, slowest)", "claude-opus-5-6")]
    static let defaultModel = "claude-haiku-5-5"
    var model = UserDefaults.standard.string(forKey: "model") ?? ClaudeSession.defaultModel
    var effort = UserDefaults.standard.string(forKey: "effort") ?? "low"
    /// What this conversation would cost at API list prices, and how many replies it took.
    private(set) var listCost = 0.0
    /// Set for a job an agent handed over: which seat its tool calls belong to, and what else it should know.
    var seatID: String?
    var extraPrompt = ""
    var onEvent: ((Event) -> Void)?
    private(set) var busy = false

    private var process: Process?
    private var stdin: FileHandle?
    private var pending = Data()
    private var stderrTail = ""
    private var toolNames: [String: String] = [:]

    var isRunning: Bool { process?.isRunning == true }

    static func claudeURL() -> URL? {
        if let p = UserDefaults.standard.string(forKey: "claudePath"), FileManager.default.isExecutableFile(atPath: p) {
            return URL(fileURLWithPath: p)
        }
        for p in ["\(Paths.home.path)/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
        where FileManager.default.isExecutableFile(atPath: p) {
            return URL(fileURLWithPath: p)
        }
        return nil
    }

    func start() throws {
        guard process == nil else { return }
        guard let claude = Self.claudeURL() else { throw SuitError("can't find the claude CLI (looked in ~/.local/bin, /opt/homebrew/bin)") }
        let relay = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).deletingLastPathComponent().appendingPathComponent("wingsuit-mcp").path
        // Claude Code gives up on a tool that is silent for 30 minutes; an OK from the user's phone can take longer.
        let mcp: JSON = ["mcpServers": ["mac": ["command": .string(relay), "timeout": 86_400_000, "args": .array((["--socket", Paths.socket] + (seatID.map { ["--seat", $0] } ?? [])).map(JSON.string))]]]
        listCost = 0
        let p = Process()
        p.executableURL = claude
        p.arguments = [
            "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
            "--include-partial-messages",
            "--model", model, "--effort", effort,
            "--tools", "",
            "--strict-mcp-config", "--mcp-config", mcp.encoded(),
            "--allowedTools", "mcp__mac",
            "--permission-mode", "dontAsk",
            "--setting-sources", "",
            "--no-session-persistence",
            "--system-prompt", SuitPrompt.system + extraPrompt,
        ]
        p.currentDirectoryURL = Paths.sessionDir
        // A clean environment: when the app is opened from a Claude Code terminal it inherits that
        // session's CLAUDE_CODE_* / CLAUDECODE / terminal variables, which must not leak into this one.
        var env = ProcessInfo.processInfo.environment.filter { k, _ in
            !(k.hasPrefix("CLAUDE_CODE_") || k == "CLAUDECODE" || k.hasPrefix("AGTERM_") || k.hasPrefix("ANTHROPIC_") || k == "MCP_CONNECTION_NONBLOCKING")
        }
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:\(Paths.home.path)/.local/bin"
        env["MAX_MCP_OUTPUT_TOKENS"] = "60000" // with maxResultSizeChars in Tools: a long page read whole reaches Claude instead of a file
        p.environment = env
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = errPipe
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            DispatchQueue.main.async { self?.consume(d) }
        }
        errPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let s = String(decoding: h.availableData, as: UTF8.self)
            DispatchQueue.main.async { self?.stderrTail = String(((self?.stderrTail ?? "") + s).suffix(2000)) }
        }
        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async {
                guard let self, self.process === proc else { return }
                outPipe.fileHandleForReading.readabilityHandler = nil
                errPipe.fileHandleForReading.readabilityHandler = nil
                self.process = nil
                self.stdin = nil
                let wasBusy = self.busy
                self.busy = false
                if wasBusy { self.onEvent?(.turnDone(isError: true, result: nil)) }
                self.onEvent?(.exited(self.stderrTail.trimmingCharacters(in: .whitespacesAndNewlines)))
            }
        }
        try p.run()
        process = p
        stdin = inPipe.fileHandleForWriting
    }

    func stop() {
        guard let p = process else { return }
        process = nil
        stdin = nil
        busy = false
        p.terminate()
    }

    func restart() throws {
        stop()
        try start()
    }

    /// Sends one user turn. `images` are PNGs.
    func send(_ text: String, images: [Data] = []) throws {
        if process == nil { try start() }
        var content: [JSON] = images.map { png in
            ["type": "image", "source": ["type": "base64", "media_type": "image/png", "data": .string(png.base64EncodedString())]]
        }
        content.append(["type": "text", "text": .string(text)])
        let msg: JSON = ["type": "user", "message": ["role": "user", "content": .array(content)]]
        log(Self.verbose ? "user \(text)" : "user turn, \(text.count) characters")
        try write(msg)
        busy = true
    }

    /// Stops the current turn (the CLI's stream-json control protocol); the session continues.
    func interrupt() {
        guard busy else { return }
        try? write(["type": "control_request", "request_id": .string(UUID().uuidString), "request": ["subtype": "interrupt"]])
    }

    private func write(_ msg: JSON) throws {
        guard let h = stdin else { throw SuitError("claude is not running") }
        try h.write(contentsOf: Data((msg.encoded() + "\n").utf8))
    }

    private func consume(_ data: Data) {
        if data.isEmpty { return }
        pending.append(data)
        while let nl = pending.firstIndex(of: 0x0A) {
            let line = pending[pending.startIndex..<nl]
            pending.removeSubrange(pending.startIndex...nl)
            guard !line.isEmpty, let m = try? JSON.parse(Data(line)) else { continue }
            handle(m)
        }
    }

    /// Tool names, sizes and timings, never what was on screen or said. Debug builds log everything.
    static let logURL = Paths.supportDir.appendingPathComponent(verbose ? "debug.log" : "session.log")

    #if DEBUG
    static let verbose = true
    #else
    static let verbose = false
    #endif

    func log(_ line: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        let data = Data("\(stamp) \(line)\n".utf8)
        if let h = try? FileHandle(forWritingTo: Self.logURL) {
            h.seekToEndOfFile()
            h.write(data)
            try? h.close()
        } else {
            FileManager.default.createFile(atPath: Self.logURL.path, contents: data, attributes: [.posixPermissions: 0o600])
        }
    }

    private func handle(_ m: JSON) {
        switch m["type"]?.string {
        case "assistant":
            for c in m["message"]?["content"]?.array ?? [] {
                if c["type"]?.string == "tool_use" { log("tool \(c["name"]?.string ?? "?")" + (Self.verbose ? " \((c["input"] ?? .null).encoded())" : "")) }
                if Self.verbose, c["type"]?.string == "text", let t = c["text"]?.string { log("text \(t.replacingOccurrences(of: "\n", with: " ⏎ "))") }
            }
        case "user":
            for c in m["message"]?["content"]?.array ?? [] where c["type"]?.string == "tool_result" {
                let body: String
                if let s = c["content"]?.string { body = s } else {
                    body = (c["content"]?.array ?? []).compactMap { $0["text"]?.string }.joined(separator: " ")
                }
                log("result\(c["is_error"]?.bool == true ? " ERROR" : "") " + (Self.verbose ? String(body.prefix(1500)) : "\(body.count) characters"))
            }
        case "result":
            listCost = m["total_cost_usd"]?.double ?? listCost
            log("turn done: \(m["subtype"]?.string ?? "?") steps=\(m["num_turns"]?.int ?? 0) ms=\(m["duration_ms"]?.int ?? 0) api_ms=\(m["duration_api_ms"]?.int ?? 0) list_cost_so_far=\(listCost)")
        default: break
        }
        switch m["type"]?.string {
        case "system" where m["subtype"]?.string == "init":
            let problems = (m["mcp_servers"]?.array ?? []).compactMap { s -> String? in
                let st = s["status"]?.string ?? "?"
                return st == "connected" ? nil : "\(s["name"]?.string ?? "?"): \(st)"
            }
            onEvent?(.ready(mcpProblems: problems))
        case "stream_event":
            let ev = m["event"]
            switch ev?["type"]?.string {
            case "message_start": onEvent?(.messageStart)
            case "content_block_delta":
                if ev?["delta"]?["type"]?.string == "text_delta", let t = ev?["delta"]?["text"]?.string { onEvent?(.text(t)) }
            default: break
            }
        case "assistant":
            for c in m["message"]?["content"]?.array ?? [] where c["type"]?.string == "tool_use" {
                let name = c["name"]?.string ?? "?"
                if let id = c["id"]?.string { toolNames[id] = name }
                onEvent?(.toolStarted(name: name, input: c["input"] ?? [:]))
            }
        case "user":
            for c in m["message"]?["content"]?.array ?? [] where c["type"]?.string == "tool_result" {
                let name = c["tool_use_id"]?.string.flatMap { toolNames[$0] } ?? "?"
                onEvent?(.toolFinished(name: name, isError: c["is_error"]?.bool == true))
            }
        case "result":
            busy = false
            let isError = m["is_error"]?.bool == true || (m["subtype"]?.string.map { $0 != "success" } ?? false)
            onEvent?(.turnDone(isError: isError, result: m["result"]?.string))
        default:
            break
        }
    }
}
