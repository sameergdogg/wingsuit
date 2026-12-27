import AppKit
import SuitCore

/// One user of the tools: the person's own conversation, an outside agent, or a job that agent handed over.
/// Each keeps its own idea of which app it is in and what it last saw.
@MainActor
final class Seat {
    let id: String
    /// The outside agent this is for; nil for the person's own conversation.
    let agent: AgentIdentity?
    /// The agent's seat that a job belongs to. Stopping one stops the other.
    let owner: Seat?
    /// The app being worked in: the one in front when asked, or the last one looked at or opened.
    var target: NSRunningApplication?
    /// What Claude last saw of each app, to report only what changed.
    var seen: [pid_t: [OutlineItem]] = [:]
    var shot: Shot?
    /// Its last look asked for a picture, because the text didn't show enough.
    var byPicture = false
    var lastTyped = ""
    /// Raised by Stop. Tools refuse until the next message or a new yes, because Claude hears about the stop late.
    var stopped = false
    /// An agent's permission for as long as its process runs.
    var admitted = false
    var declinedAt = Date.distantPast
    var lastCall = Date.distantPast
    var calls = 0

    init(id: String = UUID().uuidString, agent: AgentIdentity? = nil, owner: Seat? = nil) {
        self.id = id
        self.agent = agent
        self.owner = owner
    }

    var name: String { agent?.name ?? "Claude" }
    var active: Bool { calls > 0 || Date().timeIntervalSince(lastCall) < 5 }

    func forget() {
        seen = [:]
        shot = nil
        byPicture = false
        lastTyped = ""
    }
}

/// A job an agent handed over in words. It gets its own Claude, so it never mixes with the person's conversation.
@MainActor
final class Job {
    let id: String
    let goal: String
    let seat: Seat
    let claude = ClaudeSession()
    private(set) var steps: [String] = []
    private(set) var answer: String?
    private(set) var failed = false
    private(set) var ended: Date?
    private var turn = Date()
    private var costBefore = 0.0

    init(goal: String, owner: Seat) {
        id = String(UUID().uuidString.prefix(6)).lowercased()
        self.goal = goal
        seat = Seat(id: "job-" + id, agent: owner.agent, owner: owner)
        claude.seatID = seat.id
        claude.extraPrompt = SuitPrompt.job(for: owner.name)
    }

    var running: Bool { answer == nil }
    /// Time and cost of the latest request, not of the whole job: a follow-up starts again from zero.
    var seconds: Double { (ended ?? Date()).timeIntervalSince(turn) }
    var cost: Double { claude.listCost - costBefore }

    func send(_ text: String) throws {
        answer = nil
        failed = false
        ended = nil
        turn = Date()
        costBefore = claude.listCost
        claude.onEvent = { [weak self] ev in
            guard let self else { return }
            switch ev {
            case .toolStarted(let name, let input):
                self.steps.append(contentsOf: name.hasSuffix("__act") ? (input["steps"]?.array ?? []).map(SuitController.activity(step:)) : [SuitController.activity(name, input)])
            case .turnDone(let isError, let result):
                self.finish(result?.isEmpty == false ? result! : isError ? "It stopped early without an answer." : "Done.", failed: isError)
            case .exited(let why): self.finish("Claude ended: \(why.suffix(300))", failed: true)
            default: break
            }
        }
        try claude.send(text)
    }

    func finish(_ text: String, failed: Bool) {
        guard running else { return }
        answer = text
        self.failed = failed
        ended = Date()
        RunLog.write("end", ["run": .string(seat.id), "who": .string(seat.name), "ok": .bool(!failed), "ms": .number((Date().timeIntervalSince(turn) * 1000).rounded()),
                             "cost": .number(cost), "said": .string(String(text.prefix(400)))])
    }
}

/// One call from an outside agent. Normally the agent just waits for it. When the user is asked on their phone that can
/// take an hour, so the agent is told so and comes back for the result with `task_result`.
@MainActor
final class AgentCall {
    let id = String(UUID().uuidString.prefix(6)).lowercased()
    let owner: Seat
    /// The helper process the call came through. Once it is gone nobody is waiting any more.
    let helper: pid_t
    /// It has had its turn: from here on it isn't waiting behind another call.
    var begun = false
    /// The agent took it back.
    var dropped = false
    private(set) var ended: Date?
    private(set) var result: Result<ToolReply, Error>?
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(owner: Seat, helper: pid_t) {
        self.owner = owner
        self.helper = helper
    }

    func finish(_ r: Result<ToolReply, Error>) {
        result = r
        ended = Date()
        wake()
    }

    /// Returns when it is done, or after a moment.
    func wait() async {
        guard result == nil else { return }
        await withCheckedContinuation { c in
            waiters.append(c)
            Task {
                try? await Task.sleep(for: .milliseconds(500))
                wake()
            }
        }
    }

    private func wake() {
        let w = waiters
        waiters = []
        w.forEach { $0.resume() }
    }
}

enum Testing {
    /// A debug build started with WINGSUIT_TESTING=1 runs next to the installed copy: no hot key, and cards in the corner
    /// that can't be clicked, instead of under the user's pointer. A higher number closes unanswered cards that many times sooner.
    static let hurry: Double? = {
        #if DEBUG
        return ProcessInfo.processInfo.environment["WINGSUIT_TESTING"].flatMap(Double.init)
        #else
        return nil
        #endif
    }()
}

/// A question that is up: on the screen, and with a relay also on the user's phone.
@MainActor
final class Question {
    let seat: Seat
    let what: String
    /// The agent's call it belongs to. Nil for the user's own conversation and for jobs.
    let call: AgentCall?
    /// A relay is set up, so this one can take long and others wait for their turn instead of replacing it.
    let relay: Relay?
    var closes = Date().addingTimeInterval(patience(onPhone: false))
    /// The relay's id for the question, while the phone has it.
    var onPhone: String?
    var answeredOnPhone = false
    /// Why the phone couldn't answer this one.
    var phoneTrouble: String?
    var reply: CheckedContinuation<Answer, Never>?

    init(seat: Seat, what: String, call: AgentCall?, relay: Relay?) {
        self.seat = seat
        self.what = what
        self.call = call
        self.relay = relay
    }

    /// How long a question nobody answers stays up. The phone may be in a pocket.
    static func patience(onPhone: Bool) -> Double { (onPhone ? Double(Relay.minutes) * 60 : 180) / (Testing.hurry ?? 1) }

    /// Whoever asked is gone, so a yes would act for nobody.
    var orphaned: Bool {
        func gone(_ p: pid_t) -> Bool { kill(p, 0) != 0 && errno == ESRCH }
        return call.map { gone($0.helper) } == true || seat.agent.map { gone($0.pid) } == true
    }
}
