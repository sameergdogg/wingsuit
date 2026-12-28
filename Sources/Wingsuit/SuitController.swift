import AppKit
import Carbon.HIToolbox
import SuitCore

/// Wires it together: hot key → what's in front → Claude → tools → the Mac, with the bubble and the
/// ring showing what is going on, and a yes needed for anything risky.
@MainActor
final class SuitController {
    let model = ChatModel()
    lazy var bubble = BubbleController(model: model)
    let overlay = PointerOverlay()
    let orb = OrbController()
    let claude = ClaudeSession()
    let speech = SpeechInput()
    let speaker = Speaker()
    let interrupts = Interrupts()
    let reader = AppReader()
    private var server: UnixLineServer?
    private var agentServer: UnixLineServer?

    var speakReplies = UserDefaults.standard.object(forKey: "speakReplies") as? Bool ?? true {
        didSet { UserDefaults.standard.set(speakReplies, forKey: "speakReplies") }
    }
    var approvals = UserDefaults.standard.string(forKey: "approvals").flatMap(ApprovalMode.init) ?? .risky {
        didSet { UserDefaults.standard.set(approvals.rawValue, forKey: "approvals") }
    }

    /// Where the pointer was when the bubble was summoned; "this" is about that spot.
    private(set) var anchorPoint: CGPoint = .zero
    /// The person's own conversation.
    private let own = Seat(id: "own")
    /// Whose call is running. Calls run one at a time (`chained`), so this holds for the whole call.
    private lazy var seat = own
    private var agents: [pid_t: Seat] = [:]
    private var jobs: [String: Job] = [:]
    /// Agents the user picked "Always" for: signature key → name.
    var allowedAgents = UserDefaults.standard.dictionary(forKey: "agents") as? [String: String] ?? [:] {
        didSet { UserDefaults.standard.set(allowedAgents, forKey: "agents") }
    }
    private var target: NSRunningApplication? { get { seat.target } set { seat.target = newValue } }
    private var seen: [pid_t: [OutlineItem]] { get { seat.seen } set { seat.seen = newValue } }
    private var shot: Shot? { get { seat.shot } set { seat.shot = newValue } }
    private var lastTyped: String { get { seat.lastTyped } set { seat.lastTyped = newValue } }
    private var stopped: Bool { seat.stopped || seat.owner?.stopped == true }
    private var mode: ApprovalMode { seat.agent == nil ? approvals : approvals.forAgents(.setup()) }
    private var turnIsVoice = false
    private var turnText = ""
    private var talkTimer: Timer?
    private var lastTurn = Date.distantPast
    private var turnBegan = Date()
    private var costBefore = 0.0
    private var wait: PendingWait?
    private var card: Question?
    /// Agents' calls that were told to come back, by id.
    private var held: [String: AgentCall] = [:]
    /// The agent's call that the running code belongs to.
    @TaskLocal private static var call: AgentCall?
    /// What went wrong the last time the phone was asked.
    private var relayTrouble: String?
    private var toolChain: Task<Void, Never>?

    var trusted: Bool { AXIsProcessTrusted() }

    func start() {
        wireModel()
        wireClaude()
        startServer()
        interrupts.onStop = { [weak self] in self?.stopEverything(note: "Stopped.") }
        interrupts.start()
        bubble.panel.ignoresMouseEvents = Testing.hurry != nil
        if Testing.hurry == nil {
            HotKeys.shared.register(id: 1, keyCode: 49 /* Space */, modifiers: HotKeys.control,
                                    pressed: { [weak self] in self?.askPressed() }, released: { [weak self] in self?.askReleased() })
        }
        do { try claude.start() } catch { model.note("\(error)") }
        if !trusted { requestAccess() }
    }

    // MARK: permission

    /// macOS only lets the user turn this on. Shows the system prompt, then waits for the switch.
    func requestAccess() {
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        anchorPoint = Screens.mouseCG
        openBubble(focus: false)
        model.note("Turn on **Wingsuit** in System Settings ▸ Privacy & Security ▸ Accessibility, so it can read windows and click for you.")
        model.action = ("Open the setting", { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!) })
        Task {
            while !trusted { try? await Task.sleep(for: .seconds(1)) }
            model.action = nil
            model.messages.removeAll { $0.role == .note } // the instructions are done
            model.note("Ready. Hold ⌃Space and say what you want, or tap it to type.")
            interrupts.restart()
        }
    }

    // MARK: summoning

    /// ⌃Space: a tap opens the bubble for typing, holding it past 0.3 s is push-to-talk.
    private func askPressed() {
        anchorPoint = Screens.mouseCG
        rememberFront()
        talkTimer?.invalidate()
        talkTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.beginListening() }
        }
    }

    private func askReleased() {
        let held = talkTimer?.isValid == false
        talkTimer?.invalidate()
        talkTimer = nil
        if speech.isListening { finishListening() } else if !held { openBubble(focus: true) }
    }

    private func rememberFront() {
        if let f = Self.front { own.target = f }
    }

    private static var front: NSRunningApplication? {
        NSWorkspace.shared.frontmostApplication.flatMap { $0.processIdentifier == getpid() ? nil : $0 }
    }

    func summon() {
        anchorPoint = Screens.mouseCG
        rememberFront()
        openBubble(focus: true)
    }

    private func openBubble(focus: Bool) {
        orb.suppressed = true
        bubble.show(near: anchorPoint, focus: focus)
        model.headline = own.target?.localizedName.map { "In \($0)" }
    }

    func closeBubble() {
        stopEverything(note: nil)
        bubble.hide()
        orb.suppressed = false
        model.status = .idle
    }

    /// Stop means now: no more steps run, the pending question is a no, and Claude's turn ends.
    func stopEverything(note: String?) {
        let busyAgents = agents.values.filter(\.active), running = jobs.values.filter(\.running)
        guard claude.busy || wait != nil || card != nil || !busyAgents.isEmpty || !running.isEmpty else { return }
        if claude.busy || wait != nil { own.stopped = true }
        // An agent has to be let in again after a stop, even one that is always allowed.
        for s in busyAgents + running.compactMap(\.seat.owner) { s.stopped = true; s.admitted = false }
        for j in running { j.claude.interrupt() }
        answerApproval(.no)
        resolveWait("stopped")
        overlay.hide()
        claude.interrupt()
        speaker.stop()
        if let note { model.note(note) }
    }

    // MARK: voice

    private func beginListening() {
        Task {
            if let problem = await speech.authorize() {
                openBubble(focus: true)
                model.note(problem)
                return
            }
            openBubble(focus: false)
            speaker.stop()
            model.status = .listening
            orb.mood = .listening
            speech.onPartial = { [model] t in model.input = t }
            do { try speech.start() } catch {
                model.status = .problem("Can't listen: \(error)")
                orb.mood = .idle
            }
        }
    }

    private func finishListening() {
        Task {
            let text = await speech.stop()
            orb.mood = .idle
            model.input = ""
            model.status = claude.busy ? .working("Working…") : .idle
            guard !text.isEmpty else { return model.note("Didn't catch that. Hold ⌃Space, speak, then let go.") }
            await ask(text, voice: true)
        }
    }

    // MARK: asking Claude

    func ask(_ question: String, voice: Bool) async {
        if !bubble.isVisible { openBubble(focus: false) }
        model.messages.append(.init(role: .user, text: question))
        if wait != nil { return resolveWait("user_message", text: question) }
        if claude.busy {
            if card?.relay == nil || card?.seat === own { answerApproval(.no) } // an agent's question can stay on the phone
            own.stopped = true
            claude.interrupt()
            for _ in 0..<30 where claude.busy { try? await Task.sleep(for: .milliseconds(100)) }
        }
        // A new topic after a break starts fresh, which also keeps the conversation small and cheap.
        if Date().timeIntervalSince(lastTurn) > 900, lastTurn != .distantPast { newSession() }
        own.stopped = false
        lastTurn = Date()
        turnBegan = Date()
        costBefore = claude.listCost
        speaker.stop()
        model.status = .working("Looking…")
        orb.mood = .thinking
        let context = await contextBlock(own, under: anchorPoint)
        RunLog.write("ask", ["run": "own", "who": "you", "text": .string(question), "app": .string(own.target?.localizedName ?? ""), "voice": .bool(voice)])
        turnIsVoice = voice
        turnText = ""
        do {
            try claude.send(context + "\n\n" + question)
            model.status = .working("Thinking…")
        } catch {
            model.status = .problem("\(error)")
            orb.mood = .idle
        }
    }

    /// What a request starts from: the time, the app, and what its window shows.
    private func contextBlock(_ seat: Seat, under point: CGPoint?) async -> String {
        var lines = ["Time: \(Date().formatted(date: .complete, time: .shortened))"]
        guard trusted else { return "<context>\n\(lines[0])\nAccessibility is off, so you can't read or use apps yet. Tell the user to turn it on for Wingsuit in System Settings.\n</context>" }
        if seat.target?.isTerminated != false { seat.target = Self.front }
        guard let app = seat.target else { return "<context>\n\(lines[0])\n</context>" }
        do {
            let (snap, under, selected) = try await reader.on { [reader] in
                let s = try reader.snapshot(app)
                let h = point.flatMap { reader.hit($0) }
                return (s, h.flatMap { $0.pid == app.processIdentifier ? $0 : nil }, reader.focus(of: app.processIdentifier).selected)
            }
            seat.seen[app.processIdentifier] = snap.items
            if let u = under, !u.label.isEmpty { lines.append("Under the pointer: \(u.role) \"\(OutlineItem.clean(u.label, 300))\"") }
            if let t = selected, !t.isEmpty { lines.append("Selected text: \"\(OutlineItem.clean(t, 3000))\"") }
            lines.append(snap.text)
        } catch {
            lines.append("In front: \(app.localizedName ?? "?"). \(error)")
        }
        return "<context>\n" + lines.joined(separator: "\n") + "\n</context>"
    }

    func newSession() {
        own.forget()
        if agents.isEmpty { reader.reset() } // agents may still be using their refs
        model.messages = model.messages.suffix(1).filter { $0.role == .user }
        do { try claude.restart() } catch { model.note("\(error)") }
    }

    private func wireModel() {
        model.onSend = { [weak self] text in
            guard let self else { return }
            self.bubble.releaseKeyboard()
            Task { await self.ask(text, voice: false) }
        }
        model.onNext = { [weak self] in self?.resolveWait("next") }
        model.onStop = { [weak self] in self?.stopEverything(note: "Stopped.") }
        model.onNewChat = { [weak self] in
            guard let self else { return }
            self.stopEverything(note: nil)
            self.overlay.hide()
            self.model.messages = []
            self.model.status = .idle
            self.newSession()
        }
        model.onClose = { [weak self] in self?.closeBubble() }
        model.onMic = { [weak self] in
            guard let self else { return }
            if self.speech.isListening { self.finishListening() } else { self.beginListening() }
        }
        model.onApproval = { [weak self] a in self?.answerApproval(a) }
    }

    private func wireClaude() {
        claude.onEvent = { [weak self] ev in
            guard let self else { return }
            switch ev {
            case .ready(let problems):
                if !problems.isEmpty { self.model.note("Tools didn't connect: " + problems.joined(separator: ", ")) }
            case .messageStart:
                self.model.assistantParagraphBreak()
                if !self.turnText.isEmpty { self.turnText += " " }
            case .text(let t):
                self.turnText += t
                self.model.appendAssistant(t)
            case .toolStarted(let name, let input):
                if !name.hasSuffix("wait_for_user"), !self.own.stopped { self.model.status = .working(Self.activity(name, input)) }
            case .toolFinished:
                break
            case .turnDone(let isError, let result):
                self.orb.mood = .idle
                RunLog.write("end", ["run": "own", "who": "you", "ok": .bool(!isError), "stopped": .bool(self.own.stopped), "ms": .number((Date().timeIntervalSince(self.turnBegan) * 1000).rounded()),
                                     "cost": .number(self.claude.listCost - self.costBefore), "said": .string(String(self.turnText.prefix(400)))])
                self.lastTurn = Date()
                if self.model.status != .listening { self.model.status = isError && !self.own.stopped ? .problem("Something went wrong") : .idle }
                if isError, !self.own.stopped, let r = result, !r.isEmpty { self.model.note(String(r.prefix(300))) }
                if self.turnIsVoice, self.speakReplies, !self.own.stopped, !self.turnText.isEmpty { self.speaker.speak(self.turnText) }
            case .exited(let why):
                self.orb.mood = .idle
                self.model.status = .problem("Claude session ended")
                if !why.isEmpty { self.model.note(String(why.suffix(300))) }
            }
        }
    }

    static func activity(_ tool: String, _ input: JSON) -> String {
        switch tool.replacingOccurrences(of: "mcp__mac__", with: "") {
        case "look": return "Looking…"
        case "open":
            let t = input["target"]?.string ?? ""
            return "Opening \(OutlineItem.clean(asURL(t).map { $0.isFileURL ? $0.lastPathComponent : $0.host() ?? t } ?? t, 32))…"
        case "run_script": return "Running a script…"
        case "point_at": return "Pointing…"
        case "act":
            return activity(step: input["steps"]?[0] ?? .null)
        default: return "Working…"
        }
    }

    static func activity(step: JSON) -> String {
        switch step["do"]?.string {
        case "type": return "Typing…"
        case "key": return "Pressing \(step["keys"]?.string ?? "a key")…"
        case "pick": return "Choosing \(OutlineItem.clean(step["text"]?.string ?? "", 28))…"
        case "files": return "Choosing files…"
        case "look": return "Looking…"
        case "menu": return "\(OutlineItem.clean(step["path"]?.array?.last?.string ?? "Menu", 32))…"
        case "scroll": return "Scrolling…"
        case "drag": return "Dragging…"
        case "wait": return "Waiting for it to load…"
        default: return "Clicking…"
        }
    }

    // MARK: tool calls from Claude

    private func startServer() {
        serve(Paths.socket, keep: \.server) { [weak self] sock in
            #if !DEBUG
            guard sock.peerIsDescendant else { return nil }
            #endif
            return { req in
                guard let self else { return ToolReply("") }
                let s = req["seat"]?.string.flatMap { id in self.jobs.values.first { $0.seat.id == id }?.seat } ?? self.own
                return try await self.handle(req["tool"]?.string ?? "", req["args"] ?? [:], seat: s)
            }
        }
        // Agents the app didn't start come in through their own socket, where each one needs a yes from the user.
        serve(Paths.agentSocket, keep: \.agentServer) { [weak self] sock in
            #if !DEBUG
            guard sock.peerIsHelper(team: "9B6HPGD2B9") else { return nil }
            #endif
            guard let pid = sock.peerPid, let who = Agents.identify(Agents.ancestors(of: pid)) else { return nil }
            return { req in
                guard let self else { return ToolReply("") }
                return try await self.handle(req["tool"]?.string ?? "", req["args"] ?? [:], agent: who, helper: pid)
            }
        }
    }

    private typealias Handler = @MainActor (JSON) async throws -> ToolReply

    /// `accept` looks at who is calling, off the main thread, and returns what answers them, or nil to hang up.
    private func serve(_ path: String, keep: ReferenceWritableKeyPath<SuitController, UnixLineServer?>, accept: @escaping @Sendable (LineSocket) -> Handler?) {
        do {
            let s = try UnixLineServer(path: path)
            s.run { sock in
                guard let answer = accept(sock) else { return }
                while let line = try? sock.readLine(), let req = try? JSON.parse(line) {
                    let id = req["id"]?.int ?? 0
                    let sem = DispatchSemaphore(value: 0)
                    nonisolated(unsafe) var reply: JSON = SuitIPC.failure(id: id, "no reply")
                    Task { @MainActor in
                        defer { sem.signal() }
                        do { reply = SuitIPC.ok(id: id, try await answer(req)) } catch {
                            reply = SuitIPC.failure(id: id, "\(error)")
                        }
                    }
                    sem.wait()
                    if (try? sock.writeLine(reply.encoded())) == nil { return }
                }
            }
            self[keyPath: keep] = s
        } catch {
            model.note("Couldn't open the tool socket: \(error)")
        }
    }

    private func handle(_ tool: String, _ args: JSON, seat s: Seat) async throws -> ToolReply {
        #if DEBUG
        if let r = try await debug(tool, args) { return r }
        #endif
        let began = Date()
        s.calls += 1
        defer { s.calls -= 1; s.lastCall = Date() }
        func log(_ reply: ToolReply?, _ error: Error?) {
            var f: [String: JSON] = ["run": .string(s.id), "who": .string(s.agent == nil ? "you" : s.name), "tool": .string(tool), "args": RunLog.redact(args), "ms": .number((Date().timeIntervalSince(began) * 1000).rounded()),
                                     "app": .string(s.target?.localizedName ?? "")]
            if let r = reply {
                f["chars"] = .number(Double(r.text.count))
                let steps = RunLog.steps(in: r.text)
                if !steps.isEmpty { f["steps"] = .array(steps.map(JSON.string)) }
            }
            if let e = error { f["error"] = .string(String("\(e)".prefix(400))) }
            RunLog.write("call", f)
        }
        do {
            let r = tool == "wait_for_user" ? try await waitForUser(args, seat: s) : try await chained(s) { try await self.perform(tool, args) }
            log(r, nil)
            return r
        } catch {
            log(nil, error)
            throw error
        }
    }

    /// One thing at a time, whoever asks: steps share one mouse and keyboard.
    private func chained(_ s: Seat, _ body: @escaping @MainActor () async throws -> ToolReply) async throws -> ToolReply {
        let previous = toolChain
        let work = Task { () throws -> ToolReply in
            await previous?.value
            Self.call?.begun = true
            self.seat = s
            defer { self.seat = self.own }
            return try await body()
        }
        toolChain = Task { _ = try? await work.value }
        return try await work.value
    }

    // MARK: outside agents

    private func handle(_ tool: String, _ args: JSON, agent who: AgentIdentity, helper: pid_t) async throws -> ToolReply {
        guard SuitIPC.agentToolNames.contains(tool) else { throw SuitError("unknown tool \(tool)") }
        agents = agents.filter { kill($0.key, 0) == 0 || $0.value.active }
        let s = agents[who.pid].flatMap { $0.agent == who ? $0 : nil } ?? Seat(id: "agent-\(who.pid)", agent: who)
        agents[who.pid] = s
        if tool == "status" { return ToolReply(statusText(s)) }
        if tool == "task_result", let c = args["id"]?.string.flatMap({ held[$0] }), c.owner === s {
            if args["stop"]?.bool == true {
                c.dropped = true
                if card?.call === c { answerApproval(.silence) }
            }
            return try await reply(to: c)
        }
        let c = AgentCall(owner: s, helper: helper)
        Task {
            do { c.finish(.success(try await Self.$call.withValue(c) { try await run(tool, args, for: s) })) } catch { c.finish(.failure(error)) }
        }
        return try await reply(to: c)
    }

    /// Waits for a call to finish. While the user is being asked on their phone it answers within a minute anyway.
    private func reply(to c: AgentCall) async throws -> ToolReply {
        let began = Date()
        while true {
            if let r = c.result { return try r.get() }
            if Date().timeIntervalSince(began) > 45 {
                var why: SuitIPC.Held? = held[c.id] == nil ? nil : .working
                if let card, card.onPhone != nil { why = card.call === c ? .card("\(c.owner.name) wants to \(card.what)") : c.begun ? why : .turn }
                if let why {
                    held = held.filter { Date().timeIntervalSince($0.value.ended ?? Date()) < 900 }
                    held[c.id] = c
                    return ToolReply(SuitIPC.stillWaiting(why, id: c.id), held: c.id)
                }
            }
            await c.wait()
        }
    }

    private func run(_ tool: String, _ args: JSON, for s: Seat) async throws -> ToolReply {
        try await admit(s)
        orb.caption = s.name
        if orb.mood == .idle { orb.mood = .thinking }
        defer { settle(after: s) }
        switch tool {
        case "do_task": return try await doTask(args, for: s)
        case "task_result": return try await taskResult(args, for: s)
        default:
            if tool == "act" || tool == "open" || tool == "point_at" { try await waitForQuiet(s) }
            return try await handle(tool, args, seat: s)
        }
    }

    func disallow(_ key: String) {
        allowedAgents[key] = nil
        for s in agents.values where s.agent?.key == key { s.admitted = false }
    }

    private func statusText(_ s: Seat) -> String {
        let trust = AgentTrust.setup()
        let allowed = s.admitted || (s.agent.map { allowedAgents[$0.key] != nil } ?? false) || trust == .trusted && !s.stopped
        return "Wingsuit \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev") is running. You are \(s.name)." + (allowed ? " The user has let you in." : " The user will be asked to let you in on your first call.")
            + (trust == .trusted && approvals != .everything ? " Nothing asks the user before a step on this Mac, not even sending, deleting or paying: do only what they asked for." : "")
            + (Screens.locked ? " The Mac's screen is locked: nothing can be done in apps until the user unlocks it." : "")
            + (card.map { " " + ($0.onPhone == nil ? SuitIPC.cardIsUp : SuitIPC.phoneIsAsked) } ?? "")
            + (phone.trouble.map { " The user can't answer on their phone: \($0)." } ?? "")
            + (trusted ? "" : " Accessibility is off for Wingsuit: the user has to turn it on in System Settings > Privacy & Security > Accessibility.")
            + (CGPreflightScreenCaptureAccess() ? "" : " Screen Recording is off, so there are no screenshots; text works.")
    }

    /// The user decides which agents get in: once, for as long as the agent runs, or always.
    private func admit(_ s: Seat) async throws {
        guard let who = s.agent, !s.admitted else { return }
        try await cardIsFree()
        if s.admitted { return } // the card that was up let this agent in
        let trust = AgentTrust.setup()
        if s.stopped == false, trust == .trusted { return } // not let in for good: that ends when the file goes
        if s.stopped == false, !who.key.isEmpty, who.canRemember, allowedAgents[who.key] != nil { s.admitted = true; return }
        if Date().timeIntervalSince(s.declinedAt) < 60 { throw SuitError("The user said no to this. Don't try again unless they ask for it.") }
        let again = s.stopped
        let (a, card) = await askUser((again ? "go on using your Mac. You stopped it earlier." : "use your Mac: read windows, click and type in your apps.") + (approvals.forAgents(trust) == .never ? " It won't ask before risky steps on this Mac." : " It still asks before risky steps, and") + " Esc twice stops it.",
                                           for: s, remember: who.canRemember && !again)
        if let why = a.door(who.name) {
            if a == .no { s.declinedAt = Date() }
            throw SuitError(why + aside(a, card))
        }
        if a == .always { allowedAgents[who.key] = who.name }
        s.admitted = true
        s.stopped = false
    }

    /// An agent works while the user may be typing somewhere else, so it waits for a pause instead of taking the keyboard mid-word.
    private func waitForQuiet(_ s: Seat) async throws {
        let end = Date().addingTimeInterval(20)
        while Date().timeIntervalSince(interrupts.userActedAt) < 1.5, Date() < end {
            if s.stopped { return }
            try? await Task.sleep(for: .milliseconds(150))
        }
    }

    /// Takes the "Claude Code is working" dot away once nothing has happened for a moment.
    private func settle(after s: Seat) {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, !self.agents.values.contains(where: { $0.calls > 0 || Date().timeIntervalSince($0.lastCall) < 1.8 }), !self.jobs.values.contains(where: \.running) else { return }
            self.orb.caption = nil
            if !self.claude.busy, self.wait == nil, self.card == nil, !self.speech.isListening { self.orb.mood = .idle }
        }
    }

    private func doTask(_ args: JSON, for s: Seat) async throws -> ToolReply {
        guard let goal = args["task"]?.string, !goal.isEmpty else { throw SuitError("task is empty") }
        if Self.call?.dropped == true { throw SuitError(Self.takenBack) }
        if let j = jobs.values.first(where: { $0.running }) { throw SuitError("job \(j.id) is still running; wait for it with task_result, or stop it") }
        let j: Job
        if let id = args["follow_up_to"]?.string, let old = jobs[id], old.seat.owner === s { j = old } else {
            j = Job(goal: goal, owner: s)
            for (id, o) in jobs where !o.running && Date().timeIntervalSince(o.ended ?? Date()) > 900 { o.claude.stop(); jobs[id] = nil }
        }
        jobs[j.id] = j
        if let n = args["app"]?.string, !n.isEmpty {
            j.seat.target = try? find(app: n)
            if j.seat.target == nil { _ = try await handle("open", ["target": .string(n)], seat: j.seat) }
        }
        Self.call?.begun = true
        let context = await contextBlock(j.seat, under: nil)
        RunLog.write("ask", ["run": .string(j.seat.id), "who": .string(s.name), "text": .string(goal), "app": .string(j.seat.target?.localizedName ?? "")])
        try j.send(context + "\n\n" + goal)
        return try await outcome(of: j, wait: 45)
    }

    private func taskResult(_ args: JSON, for s: Seat) async throws -> ToolReply {
        guard let id = args["id"]?.string, let j = jobs[id], j.seat.owner === s else { throw SuitError("there is no job with that id") }
        if args["stop"]?.bool == true, j.running {
            j.seat.stopped = true
            j.claude.interrupt()
            if card?.relay != nil, card?.seat === j.seat { answerApproval(.silence) }
        }
        return try await outcome(of: j, wait: 45)
    }

    /// Answers within a minute either way, because some agents give up on a tool that takes longer.
    private func outcome(of j: Job, wait limit: Double) async throws -> ToolReply {
        let end = Date().addingTimeInterval(limit)
        while j.running, Date() < end { try? await Task.sleep(for: .milliseconds(100)) }
        if j.seat.owner?.stopped == true { throw SuitError("The user stopped it. Tell them, and don't use the Mac again until they say so.") }
        let did = j.steps.isEmpty ? "" : "\nSteps: " + j.steps.suffix(30).joined(separator: " ")
        guard let a = j.answer else {
            var asked = ""
            if let card, card.onPhone != nil {
                asked = card.seat === j.seat ? " It is waiting for the user's OK on their phone, which can take up to \(Relay.minutes) minutes: \(card.what)." : " The user hasn't answered another question on their phone yet, and it has to wait for that."
            }
            return ToolReply("Job \(j.id) is still working after \(Int(j.seconds)) s.\(asked) Call task_result with this id to wait for it.\(did)", held: j.id)
        }
        return ToolReply((j.failed ? "It did not finish: " : "") + a + "\n(job \(j.id), \(String(format: "%.0f", j.seconds)) s, $\(String(format: "%.4f", j.cost)) at API prices)" + did)
    }

    private func perform(_ tool: String, _ args: JSON) async throws -> ToolReply {
        try checkGoing()
        guard trusted else { throw SuitError("Accessibility is off for Wingsuit. Ask the user to turn it on in System Settings > Privacy & Security > Accessibility.") }
        switch tool {
        case "look": return try await look(args)
        case "act": return try await act(args)
        case "open": return try await open(args)
        case "run_script": return try await runScript(args)
        case "point_at": return try await pointAt(args)
        case "clear_pointer":
            overlay.hide()
            return ToolReply("Cleared.")
        default: throw SuitError("unknown tool \(tool)")
        }
    }

    private static let takenBack = "You took this call back, so it was not done."

    private func checkGoing() throws {
        if Self.call?.dropped == true { throw SuitError(Self.takenBack) }
        // Keys pressed now would land on the lock screen.
        if Screens.locked { throw SuitError(Answer.lockedText) }
        if stopped { throw SuitError(seat.agent == nil || seat.owner != nil ? "The user stopped you. Do nothing more and say nothing more." : "The user stopped you. Tell them, and don't use the Mac again until they say so.") }
    }

    // MARK: approvals

    /// Returns whether the yes came from the phone, and so perhaps long after the question.
    private func check(_ v: Verdict, app: NSRunningApplication? = nil) async throws -> Bool {
        switch v {
        case .allow: return false
        case .refuse(let why): throw SuitError(why)
        case .ask(let what):
            try await cardIsFree()
            try checkGoing()
            let (answer, card) = await askUser(what, for: seat, app: app)
            try checkGoing()
            if let why = answer.step(what) { throw SuitError(why + aside(answer, card)) }
            return card?.answeredOnPhone == true
        }
    }

    /// Shows the Allow card and waits for a click on it. There is no key for Allow, because Claude can press keys.
    private func askUser(_ what: String, for s: Seat, remember: Bool = false, app: NSRunningApplication? = nil) async -> (Answer, Question?) {
        let began = Date()
        let (a, c) = Screens.locked ? (.locked, nil) : await showCard(what, for: s, remember: remember, app: app)
        var f: [String: JSON] = ["who": .string(s.name == own.name ? "you" : s.name), "answer": .string(a.rawValue), "ms": .number((Date().timeIntervalSince(began) * 1000).rounded())]
        if c?.answeredOnPhone == true { f["by"] = "phone" }
        if let t = c?.phoneTrouble { f["phone"] = .string(t) }
        RunLog.write("card", f)
        return (a, c)
    }

    private func aside(_ a: Answer, _ c: Question?) -> String {
        guard a == .silence, let t = c?.phoneTrouble else { return "" }
        return " The user couldn't answer on their phone: \(t)."
    }

    /// With a relay a question can be up for an hour, so the next one waits its turn instead of pushing it away.
    private func cardIsFree() async throws {
        while card?.relay != nil {
            if Self.call?.dropped == true { throw SuitError(Self.takenBack) }
            try? await Task.sleep(for: .milliseconds(200))
        }
    }

    private func showCard(_ what: String, for s: Seat, remember: Bool, app: NSRunningApplication?) async -> (Answer, Question?) {
        answerApproval(.no)
        let opened = !bubble.isVisible
        if opened {
            anchorPoint = Testing.hurry != nil ? CGPoint(x: 0, y: Screens.primaryHeight) : Screens.mouseCG
            openBubble(focus: false)
        }
        var relay: Relay?, trouble: String?
        switch Relay.setup() {
        case .off: break
        case .ready(let r): relay = r
        case .ignored(let why): trouble = why
        }
        let c = Question(seat: s, what: what, call: Self.call, relay: relay)
        c.phoneTrouble = trouble
        let before = model.status, mood = orb.mood
        model.approval = .init(who: s.name, what: what, remember: remember)
        model.status = .working("Waiting for your OK")
        orb.mood = .waiting
        if speakReplies && turnIsVoice { speaker.speak("OK to go ahead?") }
        let answer = await withCheckedContinuation { (k: CheckedContinuation<Answer, Never>) in
            c.reply = k
            card = c
            Task { await watch(c) }
            if let relay { Task { await askPhone(c, relay, remember: remember, app: app) } }
        }
        model.status = before
        orb.mood = claude.busy ? .thinking : mood
        if opened, s.name != own.name { // it only came up for this question
            bubble.hide()
            orb.suppressed = false
        }
        return (answer, c)
    }

    /// Closes a card nobody answers.
    private func watch(_ c: Question) async {
        while card === c {
            if Date() > c.closes || c.onPhone != nil && c.orphaned { return answerApproval(Screens.locked ? .locked : .silence) }
            try? await Task.sleep(for: .milliseconds(200))
        }
    }

    private func answerApproval(_ answer: Answer) {
        guard let c = card else { return }
        card = nil
        model.approval = nil
        if let id = c.onPhone, let relay = c.relay { // answered here, so it goes away there
            c.onPhone = nil
            Task { await relay.cancel(id) }
        }
        c.reply?.resume(returning: answer)
    }

    // MARK: the user's phone

    /// Whether a relay is set up, and what is wrong with it.
    var phone: (setUp: Bool, trouble: String?) {
        switch Relay.setup() {
        case .off: (false, nil)
        case .ready: (true, relayTrouble)
        case .ignored(let why): (true, why)
        }
    }

    /// Puts the card on the user's phone too, and listens for an answer while the card is up. Whatever goes wrong here,
    /// the card on the screen still works.
    private func askPhone(_ c: Question, _ relay: Relay, remember: Bool, app: NSRunningApplication?) async {
        func lost(_ why: String) {
            if let id = c.onPhone { Task { await relay.cancel(id) } } // a yes there would do nothing any more
            c.onPhone = nil
            c.phoneTrouble = why
            c.closes = min(c.closes, Date().addingTimeInterval(Question.patience(onPhone: false)))
        }
        guard let ask = RelayAsk(who: c.seat.name, what: c.what, remember: remember) else { return lost("this step is too long to show there whole") }
        let shot = await phonePicture(of: app)
        guard card === c else { return }
        let id: String
        do { id = try await relay.send(ask, mac: Host.current().localizedName ?? "this Mac", shot: shot) } catch {
            relayTrouble = (error as? SuitError)?.description ?? "the relay can't be reached"
            return lost(relayTrouble!)
        }
        guard card === c else { return await relay.cancel(id) }
        relayTrouble = nil
        c.onPhone = id
        c.closes = Date().addingTimeInterval(Question.patience(onPhone: true))
        var failing: Date?
        while card === c {
            let began = Date()
            do {
                let heard = try await relay.hear(id, ask)
                guard card === c else { return }
                failing = nil
                switch heard {
                case .waiting: break
                case .answer(let a):
                    c.onPhone = nil
                    c.answeredOnPhone = true
                    return answerApproval(a)
                case .nothing(let why):
                    relayTrouble = why
                    return lost(why)
                }
            } catch {
                guard card === c else { return }
                if Date().timeIntervalSince(failing ?? began) > 30 {
                    relayTrouble = "the relay can't be reached"
                    return lost(relayTrouble!)
                }
                failing = failing ?? began
            }
            if Date().timeIntervalSince(began) < 1 { try? await Task.sleep(for: .seconds(1)) } // it didn't wait, so don't hammer it
        }
    }

    /// The window a step is about. No picture at all rather than a private one or one of something else.
    private func phonePicture(of app: NSRunningApplication?) async -> Data? {
        guard let app, CGPreflightScreenCaptureAccess(), !Risk.isOffLimits(app.bundleIdentifier ?? "") else { return nil }
        let pid = app.processIdentifier
        // Its frame, unless a password field has the keyboard. A web page may not tell Accessibility, but then macOS knows.
        func window() async -> CGRect? {
            IsSecureEventInputEnabled() ? nil : (try? await reader.on { [reader] in reader.focus(of: pid).secure ? nil : reader.appElement(pid).element(kAXFocusedWindowAttribute)?.frame }) ?? nil
        }
        var jpeg: Data?, done = false
        Task {
            if let f = await window(), let j = try? await Shots.small(pid: pid, frame: f), await window() != nil { jpeg = j }
            done = true
        }
        for _ in 0..<40 where !done { try? await Task.sleep(for: .milliseconds(100)) } // the question matters more than its picture
        return jpeg
    }

    /// What a step was about when the user was asked.
    private struct Moment {
        var app: NSRunningApplication
        var facts: AppFacts
        /// For keys: which field had the keyboard, and what was typed into it.
        var focus: String?
        var typed = ""
        /// For a step on one control.
        var ref: Int?
        var control: Control?
    }

    /// An hour can pass before a yes from the phone, so the step only goes ahead if it would still do what was asked.
    private func changed(since m: Moment) async -> String? {
        let name = m.facts.name, pid = m.app.processIdentifier
        let (facts, focus, _) = await facts(m.app)
        func words(_ s: String) -> String { s.filter(\.isLetter) } // unread counts in a title come and go
        if words(facts.windowTitle) != words(m.facts.windowTitle) { return "\(name) showed another window" }
        if let r = m.ref, let c = m.control {
            let now = try? await reader.on { [reader] in
                _ = try reader.snapshot(m.app)
                return try reader.current(r)
            }
            return now?.role == c.role && now?.label == c.label ? nil : "that control had changed"
        }
        guard let before = m.focus else { return nil }
        if focus != before { return "the keyboard was somewhere else in \(name)" }
        if !m.typed.isEmpty, let f = (try? await reader.on { [reader] in reader.field(of: pid) }) ?? nil, !Typed.landed(m.typed, in: f.value) { return "the text in \(name) had changed" }
        return nil
    }

    // MARK: look

    private func find(app name: String) throws -> NSRunningApplication {
        let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy != .prohibited && $0.processIdentifier != getpid() }
        // Two copies of one app can run, such as browsers with separate profiles. The one in use wins, then the one in front.
        let near = [target, Self.front].compactMap { $0?.processIdentifier }.compactMap { id in running.first { $0.processIdentifier == id } }
        let apps = near + running
        let titles = apps.map { $0.localizedName ?? "" }
        if let i = AppReader.match(name, in: titles) ?? titles.firstIndex(where: { $0.lowercased().contains(name.lowercased()) }) { return apps[i] }
        throw SuitError("\(name) isn't running; use open to start it")
    }

    private func currentApp() throws -> NSRunningApplication {
        if target?.isTerminated == true { target = nil }
        if target == nil { target = Self.front }
        guard let t = target else { throw SuitError("no app is in front; use open") }
        return t
    }

    private func look(_ args: JSON) async throws -> ToolReply {
        if let n = args["app"]?.string, !n.isEmpty { target = try find(app: n) }
        let app = try currentApp()
        if let m = args["menu"]?.string { return ToolReply(try await reader.on { [reader] in try reader.menuList(app.processIdentifier, menu: m) }) }
        let find = args["find"]?.string.flatMap { $0.isEmpty ? nil : $0 }
        let whole = args["whole"]?.bool == true
        let s = try await reader.on { [reader] in try reader.snapshot(app, find: find, whole: whole) }
        if find == nil, !whole { seen[s.pid] = s.items }
        var text = whole ? s.prose : s.text
        if let f = find, s.items.isEmpty { text = s.header + "\nNothing contains \"\(f)\"." }
        let picture = args["screenshot"]?.bool == true
        if find == nil, !whole { seat.byPicture = picture }
        return picture ? await withPicture(text, s) : ToolReply(text)
    }

    private func withPicture(_ text: String, _ s: Snapshot) async -> ToolReply {
        do {
            try await unpark(s)
            let p = try await Shots.capture(pid: s.pid, frame: s.windowFrame)
            shot = p
            return ToolReply(text + "\nScreenshot: \(Int(p.size.width))×\(Int(p.size.height)) pixels; x,y count from its top-left.", jpeg: p.jpeg)
        } catch { return ToolReply(text + "\nNo screenshot: \(error)") }
    }

    /// Brings a window out of Stage Manager's strip before it is photographed, unless that would take the keyboard from
    /// somebody who is typing.
    private func unpark(_ s: Snapshot) async throws {
        let now = await Shots.parked(pid: s.pid, frame: s.windowFrame)
        guard now.state != .no, let app = NSRunningApplication(processIdentifier: s.pid) else { return }
        guard now.state == .moving || Hands.secondsSinceUserTyped > 2 else { throw SuitError("\(s.app.name) is parked in Stage Manager's strip and the user is typing in another app. Wait a moment, then look again.") }
        if now.state == .yes { await bringForward(app) }
        var last = now.shown
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(100))
            let new = await Shots.parked(pid: s.pid, frame: s.windowFrame)
            if new.state == .no, new.shown == last { return } // it overshoots a little before it stands still
            last = new.shown
        }
        throw SuitError("\(s.app.name) is parked in Stage Manager's strip and didn't come forward. Use open to bring it to the front, then look again.")
    }

    /// Waits for the screen to stop moving, then says what is different.
    private func report(_ done: [String], app: NSRunningApplication, picture: Bool = false) async throws -> ToolReply {
        let log = done.isEmpty ? "" : done.joined(separator: "\n") + "\n"
        let before = seen[app.processIdentifier] ?? []
        var last: Snapshot?
        for i in 0..<6 {
            try? await Task.sleep(for: .milliseconds(i == 0 ? 180 : 220))
            guard let s = try? await reader.on({ [reader] in try reader.snapshot(app) }) else { continue }
            let settled = last.map { $0.items == s.items && $0.app == s.app } ?? false
            last = s
            // Still identical to before the step: give a slow app one more beat to react.
            if settled && (s.items != before || i >= 2) { break }
        }
        guard let s = last else { return ToolReply(log + "\(app.localizedName ?? "The app") can't be read right now.") }
        seen[s.pid] = s.items
        let text = log + (Outline.changes(from: before, to: s.items).map { s.header + "\n" + $0 } ?? "The screen is now:\n" + s.text)
        guard picture else { return ToolReply(text) }
        // The text can be still while the window is still drawing. A playing video never is, so don't wait for long.
        var glance = await Shots.glance(pid: s.pid, frame: s.windowFrame)
        for _ in 0..<5 {
            try? await Task.sleep(for: .milliseconds(150))
            guard let old = glance, let new = await Shots.glance(pid: s.pid, frame: s.windowFrame), new.differs(from: old) else { break }
            glance = new
        }
        return await withPicture(text, s)
    }

    // MARK: act

    private func act(_ args: JSON) async throws -> ToolReply {
        guard let steps = args["steps"]?.array, !steps.isEmpty else { throw SuitError("steps is empty") }
        var app = try currentApp()
        var done: [String] = []
        let began = Date()
        bubble.releaseKeyboard()
        for (i, step) in steps.enumerated() {
            do {
                try checkGoing()
                if interrupts.userActedAt > began, approvedAt < interrupts.userActedAt {
                    throw SuitError("The user took over the mouse or keyboard. Stop and check with them before going on.")
                }
                if let r = step["ref"]?.int {
                    let pid = try await reader.on { [reader] in try reader.current(r).pid }
                    if pid != app.processIdentifier, let other = NSRunningApplication(processIdentifier: pid) { app = other; target = other }
                }
                if seat.agent == nil { model.status = .working(Self.activity(step: step)) } // the bubble is about the user's own job
                let front = try await reader.on { [reader, pid = app.processIdentifier] in reader.front(of: pid) }
                done.append("\(i + 1). " + (try await perform(step: step, app: app)))
                if i + 1 < steps.count { await settle(after: step, front: front, app: app) }
            } catch {
                done.append("\(i + 1). FAILED: \(error)" + (i + 1 < steps.count ? " The \(steps.count - i - 1) later steps were not run." : ""))
                if stopped { throw error }
                break
            }
        }
        overlay.hide()
        // Whoever needed a picture to see this app needs the next one too: send it along instead of being asked again.
        return try await report(done, app: app, picture: args["screenshot"]?.bool ?? seat.byPicture)
    }

    /// Gives a step's effect time to appear before the next one lands: a dialog that is about to open would
    /// otherwise miss the keys meant for it.
    private func settle(after step: JSON, front: Int, app: NSRunningApplication) async {
        let kind = step["do"]?.string ?? "", combo = step["keys"]?.string.flatMap { try? KeyCombo($0) }
        guard kind == "menu" || kind == "click" || kind == "files" || kind == "key" && (combo?.cmd == true || combo?.isReturn == true) else { return }
        let opens = step["path"]?.array?.last?.string.map { $0.hasSuffix("…") || $0.hasSuffix("...") } ?? false
        let end = Date().addingTimeInterval(opens ? 2.5 : 0.35)
        while Date() < end, !stopped {
            try? await Task.sleep(for: .milliseconds(60))
            let now = try? await reader.on { [reader, pid = app.processIdentifier] in reader.front(of: pid) }
            if let now, now != front {
                try? await Task.sleep(for: .milliseconds(300)) // sliding in
                return
            }
        }
    }

    /// When the user last pressed a button on the bubble, which isn't them taking over.
    private var approvedAt = Date.distantPast

    private func facts(_ app: NSRunningApplication) async -> (AppFacts, String, Bool) {
        let name = app.localizedName ?? "?", bundle = app.bundleIdentifier ?? ""
        return (try? await reader.on { [reader] in
            let w = reader.appElement(app.processIdentifier).element(kAXFocusedWindowAttribute)
            let f = reader.focus(of: app.processIdentifier)
            return (AppFacts(name: name, bundleID: bundle, windowTitle: w?.string(kAXTitleAttribute) ?? ""), f.label, f.secure)
        }) ?? (AppFacts(name: name, bundleID: bundle), "", false)
    }

    /// Returns whether the yes came from the phone.
    @discardableResult
    private func gate(_ v: Verdict, _ m: Moment? = nil) async throws -> Bool {
        guard case .ask = v else { return try await check(v) }
        defer { approvedAt = Date() }
        guard try await check(v, app: m?.app) else { return false }
        try await waitForQuiet(seat) // they may be typing on this Mac, with the phone next to it
        try checkGoing()
        if let m, let why = await changed(since: m) { throw SuitError("The user said yes, but by then \(why). It was not done. Look again before you go on.") }
        return true
    }

    private func perform(step: JSON, app: NSRunningApplication) async throws -> String {
        let pid = app.processIdentifier
        if Risk.isOffLimits(app.bundleIdentifier ?? "") { throw SuitError("Wingsuit doesn't use \(app.localizedName ?? "this app"), because it holds passwords.") }
        let (facts, focusLabel, focusSecure) = await facts(app)
        var now = Moment(app: app, facts: facts)
        switch step["do"]?.string {
        case "click":
            return try await click(step, app: app, facts: facts, now)

        case "type":
            guard let text = step["text"]?.string, !text.isEmpty else { throw SuitError("type needs text") }
            var secure = focusSecure, label = focusLabel
            if let r = step["ref"]?.int {
                let c = try await reader.on { [reader] in try reader.current(r) }
                (secure, label) = (c.secure, c.label)
                (now.ref, now.control) = (r, c)
                try await gate(Risk.type(text, app: facts, focus: label, secure: secure, mode: mode), now)
                try await focus(c, ref: r, app: app)
            } else {
                now.focus = focusLabel
                try await gate(Risk.type(text, app: facts, focus: label, secure: secure, mode: mode), now)
            }
            let front = await bringForward(app)
            // Focus can land somewhere unexpected; look again before any key goes out.
            if (try? await reader.on { [reader] in reader.focus(of: pid).secure }) == true { throw SuitError("That is a password field. Ask the user to fill it in.") }
            let replace = step["replace"]?.bool == true, to = front ? nil : pid
            var landed = true
            for _ in 0..<(replace ? 2 : 1) { // text that didn't arrive whole gets one more try
                if replace { try await selectAll(pid, to: to) }
                let whole = await Hands.type(text, to: to) { !self.stopped }
                guard whole else { throw SuitError("stopped by the user") }
                landed = await shows(text, pid)
                if landed { break }
            }
            lastTyped = text
            return "Typed \(text.count) characters" + (label.isEmpty ? "" : " into \"\(OutlineItem.clean(label, 60))\"") + (landed ? "" : ", but the field shows something else; check it")

        case "key":
            let k = try KeyCombo(step["keys"]?.string ?? "")
            (now.focus, now.typed) = (focusLabel, lastTyped)
            try await gate(Risk.key(k, app: facts, focus: focusLabel, typed: lastTyped, mode: mode), now)
            let front = await bringForward(app)
            await Hands.key(k, to: front ? nil : pid)
            if k.isReturn { lastTyped = "" }
            return "Pressed \(k.display)"

        case "pick":
            guard let r = step["ref"]?.int, let want = step["text"]?.string else { throw SuitError("pick needs the popup's ref and the option's text") }
            let c = try await reader.on { [reader] in try reader.current(r) }
            await ring(c.element, caption: "Choosing \(OutlineItem.clean(want, 30))")
            await bringForward(app)
            // Claude may have clicked the list open already, and pressing it again would close it. A closed web list
            // still names its current choice, so one item alone doesn't count as open.
            let showing = try await reader.on { [reader] in reader.openMenuItems(pid, near: c.element) }.map(\.title)
            if showing.count < 2 { try await press(c.element) }
            var options: [String] = []
            for _ in 0..<10 {
                try? await Task.sleep(for: .milliseconds(120))
                try checkGoing()
                let open = try await reader.on { [reader] in reader.openMenuItems(pid, near: c.element) }
                options = open.map(\.title)
                guard let i = AppReader.match(want, in: options) else { continue }
                try await gate(Risk.click(role: "menu item", label: open[i].title, app: facts, mode: mode), now)
                try await press(open[i].element)
                for _ in 0..<8 {
                    try? await Task.sleep(for: .milliseconds(100))
                    if let now = try await reader.on({ c.element.string(kAXValueAttribute) ?? c.element.string(kAXTitleAttribute) }), AppReader.match(open[i].title, in: [now]) != nil { return "Picked \"\(open[i].title)\"" }
                }
                return "Chose \"\(open[i].title)\", but the popup doesn't show it; check the result"
            }
            await Hands.key(try KeyCombo("esc"), to: nil)
            throw SuitError("no option \"\(want)\"" + (options.isEmpty ? "; the list didn't open" : ". There is: " + options.prefix(40).joined(separator: ", ")))

        case "menu":
            guard let path = step["path"]?.array?.compactMap(\.string), path.count > 1 else { throw SuitError("menu needs a path such as [\"File\", \"New\"]") }
            let item = try await reader.on { [reader] in try reader.menuItem(pid, path: path) }
            if try await reader.on({ item.element.bool(kAXEnabledAttribute) }) == false { throw SuitError("\"\(item.title)\" is disabled right now") }
            try await gate(Risk.click(role: "menu item", label: item.title, app: facts, mode: mode), now)
            await bringForward(app)
            try await press(item.element)
            return "Chose \(path.joined(separator: " > "))"

        case "scroll":
            let frame: CGRect?
            if let r = step["ref"]?.int {
                frame = try await reader.on { [reader] in try reader.current(r).element.frame }
            } else {
                frame = try await reader.on { [reader] in reader.appElement(pid).element(kAXFocusedWindowAttribute)?.frame }
            }
            guard let f = frame else { throw SuitError("nothing to scroll there") }
            let p = CGPoint(x: f.midX, y: f.midY)
            await clear(p)
            await bringForward(app)
            try await reachable(p, pid: pid)
            let pages = min(10, max(0.1, step["amount"]?.double ?? 1))
            let dy = Int32(min(2000, max(200, f.height > 200 ? f.height * 0.8 : 500)) * pages), dx = Int32(500 * pages)
            switch step["direction"]?.string ?? "down" {
            case "up": await Hands.scroll(at: p, dx: 0, dy: dy)
            case "left": await Hands.scroll(at: p, dx: dx, dy: 0)
            case "right": await Hands.scroll(at: p, dx: -dx, dy: 0)
            default: await Hands.scroll(at: p, dx: 0, dy: -dy)
            }
            return "Scrolled \(step["direction"]?.string ?? "down")"

        case "drag":
            guard let s = shot, s.pid == pid else { throw SuitError("drag needs a screenshot first: look with screenshot true") }
            guard let x = step["x"]?.double, let y = step["y"]?.double, let tx = step["to_x"]?.double, let ty = step["to_y"]?.double else { throw SuitError("drag needs x, y, to_x and to_y") }
            let a = try s.screen(x, y), b = try s.screen(tx, ty)
            if mode == .everything { try await gate(.ask("drag \(step["what"]?.string ?? "something") in \(facts.name)"), now) }
            await clear(a)
            await clear(b)
            await bringForward(app)
            try await reachable(a, pid: pid)
            await Hands.drag(from: a, to: b)
            return "Dragged"

        case "wait":
            let text = { (k: String) in step[k]?.string.flatMap { $0.isEmpty ? nil : $0 } }
            let began = Date(), patience = Patience(seconds: step["seconds"]?.double, until: text("until"), gone: text("gone"))
            var last: [OutlineItem] = [], still = Date()
            // An app that has to be worked by picture shows its changes only there.
            let first = seat.byPicture && shot?.pid == pid ? shot?.glance : nil
            var glance = first
            while true {
                try checkGoing()
                if let now = try? await reader.on({ [reader] in try reader.snapshot(app) }) {
                    if now.items != last { (last, still) = (now.items, Date()) }
                    if let g = glance, let new = await Shots.glance(pid: pid, frame: now.windowFrame), new.differs(from: g) { (glance, still) = (new, Date()) }
                }
                let changed = last != seen[pid] || first.map { f in glance.map { $0.differs(from: f) } ?? false } ?? false
                if patience.over(waited: -began.timeIntervalSinceNow, changed: changed, still: -still.timeIntervalSinceNow, screen: last) { break }
                try? await Task.sleep(for: .milliseconds(patience.most > 30 ? 500 : 150))
            }
            let took = "Waited \(String(format: "%.1f", -began.timeIntervalSinceNow)) s"
            guard patience.met(last) else {
                throw SuitError("\(took), but " + (text("until").map { "\"\($0)\" hasn't appeared" } ?? "\"\(text("gone") ?? "")\" is still there") + ".")
            }
            return took

        case "files":
            return try await chooseFiles(step["paths"]?.array?.compactMap(\.string) ?? [], app: app, facts: facts, now)

        case "look": return "Looked; the result is below"

        default: throw SuitError("unknown step \"\(step["do"]?.string ?? "")\"")
        }
    }

    private func chooseFiles(_ raw: [String], app: NSRunningApplication, facts: AppFacts, _ now: Moment) async throws -> String {
        let pid = app.processIdentifier, urls = raw.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).standardizedFileURL }
        guard let one = urls.first else { throw SuitError("files needs paths") }
        let folder = one.deletingLastPathComponent(), names = urls.map(\.lastPathComponent), fm = FileManager.default
        guard urls.allSatisfy({ $0.deletingLastPathComponent() == folder }) else { throw SuitError("the files have to be in one folder; do one folder at a time") }
        func panel() async -> FilePanel? { try? await reader.on { [reader] in FilePanel.find(reader.appElement(pid)) } }
        var found = await panel()
        for _ in 0..<15 where found == nil { try? await Task.sleep(for: .milliseconds(150)); found = await panel() }
        guard let p = found else { throw SuitError("no Open or Save dialog is showing in \(facts.name)") }
        if p.saving {
            guard urls.count == 1 else { throw SuitError("a Save dialog takes one path") }
            guard fm.fileExists(atPath: folder.path) else { throw SuitError("there is no folder \(folder.path)") }
        } else if let missing = urls.first(where: { !fm.fileExists(atPath: $0.path) }) { throw SuitError("there is nothing at \(missing.path)") }
        try await gate(Risk.files(urls.map(\.path), saving: p.saving, exists: fm.fileExists(atPath: one.path), app: facts, mode: mode), now)

        guard await bringForward(app) else { throw SuitError("\(facts.name) wouldn't come to the front") }
        // Go to Folder: the folder for a save or several files, the file itself for one.
        await Hands.key(try KeyCombo("cmd+shift+g"), to: nil)
        var box: AXUIElement?
        for _ in 0..<20 where box == nil {
            try? await Task.sleep(for: .milliseconds(100))
            box = try? await reader.on { p.goToField }
        }
        guard let box else { throw SuitError("the dialog's Go to Folder box didn't open") }
        let place = p.saving || urls.count > 1 ? folder.path + "/" : one.path
        try await reader.on { _ = box.set(kAXValueAttribute, place as CFString) }
        if try await reader.on({ box.string(kAXValueAttribute) }) != place {
            await Hands.key(try KeyCombo("cmd+a"), to: nil)
            guard await Hands.type(place, to: nil, keepGoing: { !self.stopped }) else { throw SuitError("stopped by the user") }
        }
        try? await Task.sleep(for: .milliseconds(250)) // it looks the path up as it is typed
        await Hands.key(try KeyCombo("return"), to: nil)
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(100))
            if (try? await reader.on { p.goToField == nil }) == true { break }
        }
        if p.saving {
            guard let f = try await reader.on({ p.nameField }) else { throw SuitError("can't find the dialog's name box; the folder is set, so type the name yourself") }
            try await reader.on { _ = f.set(kAXValueAttribute, one.lastPathComponent as CFString) }
        } else if urls.count > 1 {
            var hit: [String: AXUIElement] = [:]
            for _ in 0..<20 where hit.count < names.count {
                try? await Task.sleep(for: .milliseconds(150))
                guard let r = try await reader.on({ p.rows(named: Set(names)) }) else { continue }
                hit = r.rows
                if hit.count == names.count {
                    let picked = names.compactMap { hit[$0] } as CFArray
                    let ok = try await reader.on { r.list.set(kAXSelectedRowsAttribute, picked) || r.list.set(kAXSelectedChildrenAttribute, picked) }
                    guard ok else { throw SuitError("the folder is open, but this dialog doesn't let several files be picked at once; do them one at a time") }
                }
            }
            let left = names.filter { hit[$0] == nil }
            guard left.isEmpty else { throw SuitError("the folder is open, but these aren't in the list: \(left.joined(separator: ", ")). Do them one at a time") }
        }
        var ready = false
        for _ in 0..<15 where !ready {
            try? await Task.sleep(for: .milliseconds(120))
            ready = (try? await reader.on { p.confirmButton?.bool(kAXEnabledAttribute) == true }) ?? false
        }
        guard ready, let b = try await reader.on({ p.confirmButton }) else { throw SuitError("the dialog's button stayed off, so it doesn't accept \(names.joined(separator: ", "))") }
        try checkGoing()
        try await press(b)
        return (p.saving ? "Saved to " : "Opened ") + (urls.count == 1 ? one.path : "\(urls.count) files from \(folder.path)")
    }

    private static let pressable: Set<String> = ["button", "link", "menu item", "checkbox", "radio", "popup", "menu button", "disclosure", "tab", "switch", "group"]

    private func click(_ step: JSON, app: NSRunningApplication, facts: AppFacts, _ moment: Moment) async throws -> String {
        let count = step["count"]?.int ?? 1, right = step["button"]?.string == "right"
        let pid = app.processIdentifier
        if let r = step["ref"]?.int {
            let c = try await reader.on { [reader] in try reader.current(r) }
            let live = try await reader.on { c.element.frame }
            guard live != nil || c.role == "menu item" else { throw SuitError("[\(r)] is gone; look again") }
            var now = moment
            (now.ref, now.control) = (r, c)
            if !right { try await gate(Risk.click(role: c.role, label: c.label, app: facts, mode: mode), now) }
            let name = c.label.isEmpty ? c.role : "\"\(OutlineItem.clean(c.label, 60))\""
            await ring(c.element, caption: c.label.isEmpty ? "Clicking" : OutlineItem.clean(c.label, 40))
            // Pressing through Accessibility works without the mouse and even in the background.
            if !right, count == 1, Self.pressable.contains(c.role), try await reader.on({ c.element.actions.contains(kAXPressAction) }) {
                try await press(c.element)
                return "Clicked \(name)"
            }
            if !right, count == 1, ["field", "text area", "combo box"].contains(c.role) {
                try await focus(c, ref: r, app: app)
                return "Clicked into \(name)"
            }
            await bringForward(app)
            _ = try? await reader.on { AXUIElementPerformAction(c.element, "AXScrollToVisible" as CFString) }
            guard let f = try await reader.on({ c.element.frame }), f.width > 0 else { throw SuitError("[\(r)] isn't visible; scroll to it first") }
            let p = CGPoint(x: f.midX, y: f.midY)
            await clear(p)
            try await reachable(p, pid: pid)
            await Hands.click(p, count: count, right: right)
            return "\(right ? "Right-clicked" : count > 1 ? "Double-clicked" : "Clicked") \(name)"
        }
        guard let x = step["x"]?.double, let y = step["y"]?.double else { throw SuitError("click needs a ref, or x and y") }
        guard let s = shot, s.pid == pid else { throw SuitError("x,y need a screenshot of this app first: look with screenshot true") }
        let p = try s.screen(x, y)
        await clear(p)
        await bringForward(app)
        try await reachable(p, pid: pid)
        // Judge the click by what is really there, and by what Claude says it is.
        let real = try await reader.on { [reader] in reader.hit(p) }
        let said = step["what"]?.string ?? ""
        if !right {
            let byReal = Risk.click(role: real?.role ?? "point", label: real?.label ?? "", app: facts, mode: mode)
            if try await gate(byReal == .allow ? Risk.click(role: "point", label: said, app: facts, mode: mode) : byReal, moment) {
                await bringForward(app)
                try await reachable(p, pid: pid)
                guard try await reader.on({ [reader] in reader.hit(p)?.label }) == real?.label else { throw SuitError("The user said yes, but by then something else was at that spot. It was not done. Look again before you go on.") }
            }
        }
        await overlay.show(.init(frame: { CGRect(x: p.x - 14, y: p.y - 14, width: 28, height: 28) }, caption: said.isEmpty ? "Clicking" : OutlineItem.clean(said, 40)), flash: 0.8)
        await Hands.click(p, count: count, right: right)
        return "Clicked \(real.map { $0.label.isEmpty ? $0.role : "\"\(OutlineItem.clean($0.label, 60))\"" } ?? "(\(Int(x)), \(Int(y)))")"
    }

    private func press(_ e: AXUIElement) async throws {
        let r = try await reader.on { AXUIElementPerformAction(e, kAXPressAction as CFString) }
        // Opening a menu or a dialog often times out here because the app is busy showing it.
        guard r == .success || r == .cannotComplete else { throw SuitError("the app refused the click (\(r.rawValue)); look again, or click it by x,y from a screenshot") }
    }

    /// Selects what a field holds, and waits until it is selected: a browser takes ⌘A the long way round, so it can land
    /// after the first letters that follow and wipe them out. An empty field needs no selecting.
    private func selectAll(_ pid: pid_t, to: pid_t?) async throws {
        let read = { [reader] in (try? await reader.on { reader.field(of: pid) }) ?? nil }
        if let f = await read(), f.value.isEmpty { return }
        await Hands.key(try KeyCombo("cmd+a"), to: to)
        for _ in 0..<12 {
            try? await Task.sleep(for: .milliseconds(40))
            guard let f = await read() else { return }
            if f.selected + 1 >= f.value.utf16.count { return }
        }
    }

    /// Whether the text arrived. Yes when the field doesn't say, or when Return may have sent it off already.
    private func shows(_ text: String, _ pid: pid_t) async -> Bool {
        guard !text.contains(where: { $0.isNewline || $0 == "\t" }) else { return true }
        for _ in 0..<8 {
            guard let f = (try? await reader.on { [reader] in reader.field(of: pid) }) ?? nil else { return true }
            if Typed.landed(text, in: f.value) { return true }
            try? await Task.sleep(for: .milliseconds(75))
        }
        return false
    }

    private func focus(_ c: Control, ref: Int, app: NSRunningApplication) async throws {
        await ring(c.element, caption: "Typing here")
        await bringForward(app)
        let ok = try await reader.on { () -> Bool in
            c.element.set(kAXFocusedAttribute, kCFBooleanTrue)
            usleep(60_000)
            return c.element.bool(kAXFocusedAttribute) == true
        }
        if ok { return }
        guard let f = try await reader.on({ c.element.frame }), f.width > 0 else { throw SuitError("[\(ref)] is gone; look again") }
        let p = CGPoint(x: f.midX, y: f.midY)
        await clear(p)
        try await reachable(p, pid: app.processIdentifier)
        await Hands.click(p, count: 1, right: false)
        try? await Task.sleep(for: .milliseconds(80))
    }

    @discardableResult
    private func bringForward(_ app: NSRunningApplication) async -> Bool {
        let w = try? await reader.on { [reader] in reader.appElement(app.processIdentifier).element(kAXFocusedWindowAttribute) }
        return await Hands.activate(app, window: w ?? nil, reader: reader)
    }

    private func ring(_ e: AXUIElement, caption: String) async {
        let shown = await overlay.show(.init(frame: { [reader] in (try? await reader.on { e.frame }) ?? nil }, caption: caption), flash: 0.8)
        if shown { try? await Task.sleep(for: .milliseconds(120)) } // long enough to see where it goes
    }

    /// Moves the bubble off a point the mouse is about to use.
    private func clear(_ p: CGPoint) async {
        guard bubble.covers(p) else { return }
        bubble.moveOutOfTheWay(of: CGRect(x: p.x - 10, y: p.y - 10, width: 20, height: 20))
        try? await Task.sleep(for: .milliseconds(60))
    }

    /// The mouse only goes where the app it's meant for is actually on top.
    private func reachable(_ p: CGPoint, pid: pid_t) async throws {
        guard !bubble.covers(p) else { throw SuitError("Wingsuit's own bubble is in the way; ask the user to move it") }
        if let h = try await reader.on({ [reader] in reader.hit(p) }), h.pid != pid {
            let who = NSRunningApplication(processIdentifier: h.pid)?.localizedName ?? "another app"
            throw SuitError("\(who) is covering that spot")
        }
    }

    // MARK: open

    private func open(_ args: JSON) async throws -> ToolReply {
        guard let raw = args["target"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { throw SuitError("target is empty") }
        let ws = NSWorkspace.shared
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        var with: URL?
        if let n = args["with"]?.string, !n.isEmpty { with = try appURL(n) }
        var opened: NSRunningApplication?
        if let url = Self.asURL(raw) {
            if url.isFileURL, !FileManager.default.fileExists(atPath: url.path) { throw SuitError("there is nothing at \(url.path)") }
            try await gate(Risk.open(url: url, mode: mode))
            if url.isFileURL, url.pathExtension == "app" { opened = try await ws.openApplication(at: url, configuration: cfg) }
            else if let with { opened = try await ws.open([url], withApplicationAt: with, configuration: cfg) }
            else { opened = try await ws.open(url, configuration: cfg) }
        } else {
            let url = try appURL(raw)
            try await gate(Risk.open(url: url, mode: mode))
            opened = try await ws.openApplication(at: url, configuration: cfg)
        }
        guard let app = opened else { return ToolReply("Opened \(raw).") }
        target = app
        for _ in 0..<30 where !app.isFinishedLaunching { try? await Task.sleep(for: .milliseconds(100)) }
        await Hands.activate(app, window: nil, reader: reader)
        if raw.lowercased().hasPrefix("http") { try? await Task.sleep(for: .milliseconds(700)) } // the page
        for _ in 0..<12 { // the first window
            let has = (try? await reader.on { [reader] in !reader.appElement(app.processIdentifier).elements(kAXWindowsAttribute).isEmpty }) ?? false
            if has { break }
            try? await Task.sleep(for: .milliseconds(150))
        }
        seen[app.processIdentifier] = []
        if Risk.isOffLimits(app.bundleIdentifier ?? "") { return ToolReply("Opened \(app.localizedName ?? raw). It holds passwords, so the rest is up to the user.") }
        return try await report(["Opened \(app.localizedName ?? raw)."], app: app)
    }

    static func asURL(_ s: String) -> URL? {
        if s.hasPrefix("/") || s.hasPrefix("~") { return URL(fileURLWithPath: (s as NSString).expandingTildeInPath) }
        if let u = URL(string: s), let scheme = u.scheme, scheme.count > 1, s.contains(":") { return u }
        // "youtube.com/feed" but not "Notes" or "TextEdit.app"
        if !s.contains(" "), let dot = s.split(separator: "/").first?.lastIndex(of: "."), !s.hasSuffix(".app"), s.distance(from: dot, to: s.endIndex) > 2 { return URL(string: "https://" + s) }
        return nil
    }

    private func appURL(_ name: String) throws -> URL {
        let want = name.lowercased().replacingOccurrences(of: ".app", with: "")
        if let r = NSWorkspace.shared.runningApplications.first(where: { $0.activationPolicy == .regular && $0.localizedName?.lowercased() == want }), let u = r.bundleURL { return u }
        var all: [URL] = []
        for d in ["/Applications", "/System/Applications", "/System/Applications/Utilities", "/Applications/Utilities", Paths.home.path + "/Applications", "/System/Library/CoreServices", "/System/Library/CoreServices/Applications"] {
            all += ((try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: d), includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension == "app" }
        }
        func n(_ u: URL) -> String { u.deletingPathExtension().lastPathComponent.lowercased() }
        if let u = all.first(where: { n($0) == want }) ?? all.first(where: { n($0).hasPrefix(want) }) ?? all.first(where: { n($0).contains(want) }) { return u }
        throw SuitError("no app called \(name) is installed")
    }

    // MARK: scripts

    private func runScript(_ args: JSON) async throws -> ToolReply {
        guard let code = args["code"]?.string, !code.isEmpty else { throw SuitError("code is empty") }
        let lang = args["language"]?.string ?? "shell"
        try await gate(Risk.script(language: lang, code: code, mode: mode))
        let p = Process()
        p.executableURL = URL(fileURLWithPath: lang == "applescript" ? "/usr/bin/osascript" : "/bin/zsh")
        p.arguments = lang == "applescript" ? ["-e", code] : ["-f", "-c", code]
        p.currentDirectoryURL = Paths.home
        var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("CLAUDE") && !$0.key.hasPrefix("ANTHROPIC") }
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:\(Paths.home.path)/.local/bin"
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        p.standardInput = FileHandle.nullDevice
        try p.run()
        let reading = Task.detached { pipe.fileHandleForReading.readDataToEndOfFile() }
        let end = Date().addingTimeInterval(60)
        while p.isRunning {
            if stopped || Date() > end { p.terminate(); throw SuitError(stopped ? "stopped by the user" : "it ran for 60 seconds and was ended") }
            try? await Task.sleep(for: .milliseconds(40))
        }
        let text = String(decoding: await reading.value, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let shown = text.count > 8000 ? String(text.prefix(8000)) + "\n… (\(text.count) characters in all)" : text
        if p.terminationStatus != 0 { throw SuitError("exit \(p.terminationStatus): \(shown)") }
        return ToolReply(shown.isEmpty ? "Done, no output." : shown)
    }

    // MARK: showing the user

    private func pointAt(_ args: JSON) async throws -> ToolReply {
        let caption = args["caption"]?.string ?? "", step = args["step"]?.string
        let frame: () async -> CGRect?
        if let r = args["ref"]?.int {
            let c = try await reader.on { [reader] in try reader.current(r) }
            frame = { [reader] in (try? await reader.on { c.element.frame }) ?? nil }
        } else if let s = shot, let x = args["x"]?.double, let y = args["y"]?.double {
            let o = try s.screen(x, y)
            let rect = CGRect(x: o.x, y: o.y, width: max(20, (args["width"]?.double ?? 30) * s.scale), height: max(20, (args["height"]?.double ?? 30) * s.scale))
            frame = { rect }
        } else { throw SuitError("point_at needs a ref, or x and y from a screenshot") }
        if let app = target { await bringForward(app) }
        guard await overlay.show(.init(frame: frame, caption: caption, step: step)) else { throw SuitError("that isn't on screen right now") }
        if let r = overlay.screenRect { bubble.moveOutOfTheWay(of: r.insetBy(dx: -10, dy: -60)) }
        return ToolReply("Shown.")
    }

    private final class PendingWait {
        var continuation: CheckedContinuation<(String, String?), Never>
        var monitor: Any?
        var timer: Task<Void, Never>?
        init(_ c: CheckedContinuation<(String, String?), Never>) { continuation = c }
    }

    private func waitForUser(_ args: JSON, seat s: Seat) async throws -> ToolReply {
        await toolChain?.value // a point_at sent alongside goes first
        if s.stopped { throw SuitError("The user stopped you. Do nothing more and say nothing more.") }
        resolveWait("timeout")
        let limit = min(300, max(5, args["timeout_seconds"]?.double ?? 90))
        model.status = .waiting
        orb.mood = .waiting
        let (outcome, text) = await withCheckedContinuation { (c: CheckedContinuation<(String, String?), Never>) in
            let w = PendingWait(c)
            wait = w
            w.monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp]) { [weak self] _ in
                let p = Screens.mouseCG
                MainActor.assumeIsolated {
                    if self?.overlay.screenRect?.insetBy(dx: -6, dy: -6).contains(p) == true { self?.resolveWait("clicked") }
                }
            }
            w.timer = Task { [weak self] in
                try? await Task.sleep(for: .seconds(limit))
                if !Task.isCancelled, self?.wait === w { self?.resolveWait("timeout") }
            }
        }
        if let text { return ToolReply("Outcome: user_message. They said: \(text)") }
        guard outcome == "clicked" || outcome == "next", let app = s.target else { return ToolReply("Outcome: \(outcome)") }
        overlay.hide()
        return try await chained(s) { try await self.report(["Outcome: \(outcome)"], app: app) }
    }

    private func resolveWait(_ outcome: String, text: String? = nil) {
        guard let w = wait else { return }
        wait = nil
        if let m = w.monitor { NSEvent.removeMonitor(m) }
        w.timer?.cancel()
        if model.status == .waiting { model.status = claude.busy ? .working("Thinking…") : .idle }
        orb.mood = claude.busy ? .thinking : .idle
        w.continuation.resume(returning: (outcome, text))
    }

    // MARK: test hooks (debug builds only)

    #if DEBUG
    private func debug(_ tool: String, _ args: JSON) async throws -> ToolReply? {
        switch tool {
        case "debug_ask":
            if let n = args["app"]?.string { own.target = try find(app: n) }
            if let p = args["pid"]?.int { own.target = NSRunningApplication(processIdentifier: pid_t(p)) }
            anchorPoint = CGPoint(x: args["at_x"]?.double ?? 60, y: args["at_y"]?.double ?? 60)
            let q = args["text"]?.string ?? ""
            Task { await self.ask(q, voice: false) }
        case "debug_new": model.onNewChat?()
        case "debug_answer": answerApproval(args["always"]?.bool == true ? .always : args["yes"]?.bool == true ? .yes : .no)
        case "debug_next": resolveWait("next")
        case "debug_stop": stopEverything(note: "Stopped.")
        case "debug_close": closeBubble()
        case "debug_state":
            return ToolReply(JSON.object([
                "status": .string("\(model.status)"), "busy": .bool(claude.busy), "approval": model.approval.map { .string($0.what) } ?? .null, "phone": .bool(card?.onPhone != nil), "asking": .string(model.approval?.who ?? ""), "waiting": .bool(wait != nil),
                "bubble": .array(Screens.cgRect(bubble.panel.frame).numbers), "ring": overlay.screenRect.map { .array($0.numbers) } ?? .null,
                "cost": .number(claude.listCost), "messages": .array(model.messages.map { ["role": .string("\($0.role)"), "text": .string($0.text)] }),
            ]).encoded())
        case "debug_raw": // call a tool without Claude
            own.stopped = false
            if let p = args["pid"]?.int { target = NSRunningApplication(processIdentifier: pid_t(p)) }
            return try await perform(args["tool"]?.string ?? "", args["args"] ?? [:])
        default: return nil
        }
        return ToolReply("ok")
    }
    #endif
}

#if DEBUG
private extension CGRect {
    var numbers: [JSON] { [.number(minX), .number(minY), .number(width), .number(height)] }
}
#endif
