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
