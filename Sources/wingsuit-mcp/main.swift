// The helper next to the app. Every way in ends at the running app over a Unix socket, because the app
// holds the Accessibility permission, draws on screen and asks the user.
//
//   wingsuit-mcp --socket PATH [--seat ID]   MCP server for the `claude` the app starts itself
//   wingsuit mcp                             MCP server (stdio) for any other agent
//   wingsuit do "…" | look | act | open …    the same tools for an agent, or a person, with only a shell
import Foundation
import SuitCore

let args = Array(CommandLine.arguments.dropFirst())

func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}

let inside = option("--socket") // started by the app itself
let socketPath = inside ?? Paths.agentSocket
let seat = option("--seat")
let tools = inside == nil ? SuitIPC.agentTools : SuitIPC.tools
let toolNames = Set(tools.compactMap { $0["name"]?.string })

struct Reply {
    var text: String
    var image: String?
    var failed = false
    /// Not finished yet: the id to ask again with.
    var held: String?
}

/// Starts the app this helper belongs to when an agent needs it and it isn't running.
func launchApp() -> Bool {
    let me = URL(fileURLWithPath: CommandLine.arguments[0].contains("/") ? CommandLine.arguments[0] : (Bundle.main.executablePath ?? "")).resolvingSymlinksInPath()
    let app = me.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    guard app.pathExtension == "app" else { return false }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    p.arguments = ["-g", app.path]
    guard (try? p.run()) != nil else { return false }
    p.waitUntilExit()
    for _ in 0..<40 {
        if (try? LineSocket.unix(path: socketPath, timeout: 1)) != nil { return true }
        usleep(150_000)
    }
    return false
}

/// One connection per call: wait_for_user can block for minutes and must not hold up the rest.
func call(_ tool: String, _ a: JSON) -> Reply {
    func attempt() throws -> Reply {
        // An agent gets an answer in time, even if it is "still waiting". The app's own Claude waits as long as the user
        // needs: if the app goes away, the connection does too.
        let s = try LineSocket.unix(path: socketPath, timeout: inside == nil ? 330 : 0)
        try s.writeLine(SuitIPC.request(id: 1, tool: tool, args: a, seat: seat).encoded())
        let r = try JSON.parse(try s.readLine())
        guard r["ok"]?.bool == true else { return Reply(text: r["error"]?.string ?? "unknown error", failed: true) }
        return Reply(text: r["text"]?.string ?? "", image: r["image"]?.string, held: r["held"]?.string)
    }
    do { return try attempt() } catch SocketError.connect where inside == nil {
        guard launchApp() else { return Reply(text: "Wingsuit isn't running and couldn't be started. Ask the user to open it.", failed: true) }
        return (try? attempt()) ?? Reply(text: "Wingsuit started but isn't answering.", failed: true)
    } catch { return Reply(text: "Wingsuit is not reachable (\(error)).", failed: true) }
}

// MARK: MCP

func serveMCP() {
    let out = FileHandle.standardOutput
    let lock = NSLock()
    @Sendable func send(_ m: JSON) {
        lock.lock()
        defer { lock.unlock() }
        out.write(Data((m.encoded() + "\n").utf8))
    }
    @Sendable func reply(_ id: JSON, _ result: JSON) { send(["jsonrpc": "2.0", "id": id, "result": result]) }
    @Sendable func fail(_ id: JSON, _ code: Int, _ message: String) {
        send(["jsonrpc": "2.0", "id": id, "error": ["code": .number(Double(code)), "message": .string(message)]])
    }
    func handle(_ msg: JSON) {
        guard let method = msg["method"]?.string else { return }
        let id = msg["id"] // nil for notifications
        switch method {
        case "initialize":
            guard let id else { return }
            var r: [String: JSON] = ["protocolVersion": "2025-06-18", "capabilities": ["tools": ["listChanged": false]],
                                     "serverInfo": ["name": inside == nil ? "wingsuit" : "mac", "title": "Wingsuit", "version": "0.2.0"]]
            if inside == nil { r["instructions"] = .string(SuitIPC.agentInstructions) }
            reply(id, .object(r))
        case "ping":
            if let id { reply(id, [:]) }
        case "tools/list":
            if let id { reply(id, ["tools": .array(tools)]) }
        case "tools/call":
            guard let id else { return }
            let name = msg["params"]?["name"]?.string ?? "", a = msg["params"]?["arguments"] ?? [:]
            guard toolNames.contains(name) else { return fail(id, -32602, "unknown tool \"\(name)\"") }
            pending.enter()
            DispatchQueue.global().async {
                let r = call(name, a)
                var content: [JSON] = [["type": "text", "text": .string(r.text)]]
                if let i = r.image { content.append(["type": "image", "data": .string(i), "mimeType": "image/jpeg"]) }
                reply(id, ["content": .array(content), "isError": .bool(r.failed)])
                pending.leave()
            }
        default:
            if method.hasPrefix("notifications/") { return }
            if let id { fail(id, -32601, "method not found: \(method)") }
        }
    }
    let pending = DispatchGroup()
    while let line = readLine(strippingNewline: true) {
        if line.trimmingCharacters(in: .whitespaces).isEmpty { continue }
        guard let msg = try? JSON.parse(line) else {
            fail(.null, -32700, "parse error")
            continue
        }
        if case .array(let batch) = msg { batch.forEach(handle) } else { handle(msg) }
    }
    _ = pending.wait(timeout: .now() + 2) // stdin closed: let in-flight replies finish
}

// MARK: command line

let usage = """
    wingsuit: use this Mac's apps from a shell or an agent

      wingsuit do "what to do" [--app NAME] [--follow JOB]   hand over a job; waits and prints the report
      wingsuit look [APP] [--find TEXT] [--whole] [--menu NAME] [--screenshot FILE.jpg]
      wingsuit act '[{"do":"click","ref":12},{"do":"type","text":"hi"}]'
      wingsuit open TARGET [--with APP]
      wingsuit status
      wingsuit logs [DAYS]      what ran, what failed, what was slow
      wingsuit mcp              MCP server on stdin/stdout, for agents
    """

func finish(_ r: Reply) -> Never {
    print(r.text)
    exit(r.failed ? 1 : 0)
}

/// A shell command has nobody to come back later, so it waits until the call or the job is really done.
func whole(_ tool: String, _ a: JSON) -> Reply {
    var r = call(tool, a)
    while let id = r.held { r = call("task_result", ["id": .string(id)]) }
    return r
}

func object(_ pairs: [(String, JSON?)]) -> JSON { .object(Dictionary(uniqueKeysWithValues: pairs.compactMap { k, v in v.map { (k, $0) } })) }

/// Somebody watching a terminal should know why nothing is happening.
func explainWaiting() {
    @Sendable func say(_ t: String) { FileHandle.standardError.write(Data((t + "\n").utf8)) }
    DispatchQueue.global().async {
        var said = false
        for pause in [1.5, 4.5] { // putting it on the phone takes a moment
            Thread.sleep(forTimeInterval: pause)
            guard let s = try? LineSocket.unix(path: socketPath, timeout: 2), (try? s.writeLine(SuitIPC.request(id: 1, tool: "status", args: [:], seat: seat).encoded())) != nil,
                  let t = try? JSON.parse(s.readLine())["text"]?.string else { return }
            if t.contains(SuitIPC.phoneIsAsked) { return say("Wingsuit is asking on the user's phone and on the screen, and waits up to \(Relay.minutes) minutes. Keep this command running.") }
            if t.contains(SuitIPC.cardIsUp), !said {
                say("Wingsuit is showing a card on the screen and waits up to 3 minutes for someone to press Allow.")
                said = true
            }
        }
    }
}

/// What follows the command, without the options and their values.
let words: [String] = {
    var w: [String] = [], i = 1
    while i < args.count {
        if args[i] == "--whole" { i += 1 } else if args[i].hasPrefix("--") { i += 2 } else { w.append(args[i]); i += 1 }
    }
    return w
}()

if inside == nil, ["do", "look", "act", "open"].contains(args.first ?? "") { explainWaiting() }

switch args.first {
case _ where inside != nil, "mcp":
    serveMCP()
case "do":
    guard let goal = words.first else { print(usage); exit(2) }
    finish(whole("do_task", object([("task", .string(goal)), ("app", option("--app").map(JSON.string)), ("follow_up_to", option("--follow").map(JSON.string))])))
case "look":
    let shot = option("--screenshot")
    let r = whole("look", object([("app", words.first.map(JSON.string)), ("find", option("--find").map(JSON.string)), ("menu", option("--menu").map(JSON.string)),
                                 ("whole", args.contains("--whole") ? .bool(true) : nil), ("screenshot", shot == nil ? nil : .bool(true))]))
    if let shot, let i = r.image, let d = Data(base64Encoded: i) { try? d.write(to: URL(fileURLWithPath: shot)) }
    finish(r)
case "act":
    guard let t = words.first, let steps = try? JSON.parse(t), steps.array != nil else { print("act takes a JSON list of steps\n\n" + usage); exit(2) }
    finish(whole("act", ["steps": steps]))
case "open":
    guard let t = words.first else { print(usage); exit(2) }
    finish(whole("open", object([("target", .string(t)), ("with", option("--with").map(JSON.string))])))
case "status": finish(call("status", [:]))
case "logs": print(RunLog.summary(RunLog.read(days: words.first.flatMap(Int.init) ?? 7)))
default:
    print(usage)
    exit(args.isEmpty || args.first == "help" || args.first == "--help" ? 0 : 2)
}
