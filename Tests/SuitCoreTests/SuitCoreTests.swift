import Foundation
import Testing
@testable import SuitCore

private let mail = AppFacts(name: "Mail", bundleID: "com.apple.mail")
private let slack = AppFacts(name: "Slack", bundleID: "com.tinyspeck.slackmacgap")
private let term = AppFacts(name: "agterm", bundleID: "com.umputun.agterm")
private let chrome = AppFacts(name: "Google Chrome", bundleID: "com.google.Chrome", windowTitle: "Recipes")

private func asks(_ v: Verdict) -> Bool { if case .ask = v { return true }; return false }

@Test func toolCatalogParses() {
    #expect(SuitIPC.tools.compactMap { $0["name"]?.string } == ["look", "act", "open", "run_script", "point_at", "wait_for_user", "clear_pointer"])
}

@Test func keyCombos() throws {
    let s = try KeyCombo("Cmd+Shift+S")
    #expect(s.code == 1 && s.cmd && s.shift && !s.option)
    #expect(try KeyCombo("enter").isReturn)
    #expect(try KeyCombo("cmd++").name == "=")
    #expect(try KeyCombo("cmd++").shift)
    #expect(throws: SuitError.self) { try KeyCombo("cmd") }
    #expect(throws: SuitError.self) { try KeyCombo("a+b") }
    #expect(throws: SuitError.self) { try KeyCombo("banana") }
}

@Test(arguments: ["Send", "Delete", "Move to Trash", "Buy now", "Place order", "Don’t Save", "Pay $12.00", "Empty Trash…", "Accept", "Log Out Alex…"])
func riskyClicksAsk(_ label: String) {
    #expect(asks(Risk.click(role: "button", label: label, app: mail, mode: .risky)))
}

@Test(arguments: ["Reply", "New Message", "Sent", "Sort order", "Search", "Settings", "Compose", "Sender options", "Posts", "Sign in", "Close"])
func ordinaryClicksDont(_ label: String) {
    #expect(Risk.click(role: "button", label: label, app: mail, mode: .risky) == .allow)
}

@Test func labelsOnlyCountWhereAClickMeansThem() {
    #expect(Risk.click(role: "row", label: "Trash", app: mail, mode: .risky) == .allow)
    #expect(Risk.click(role: "link", label: "How to send money to a friend abroad", app: chrome, mode: .risky) == .allow)
    #expect(asks(Risk.click(role: "point", label: "Send button", app: chrome, mode: .risky)))
    #expect(Risk.click(role: "button", label: "Delete", app: AppFacts(name: "Calculator", bundleID: "com.apple.calculator"), mode: .risky) == .allow)
}

@Test func togglesOnlyAskForConsent() {
    #expect(Risk.click(role: "checkbox", label: "Send me a copy", app: chrome, mode: .risky) == .allow)
    #expect(Risk.click(role: "tab", label: "Call log", app: chrome, mode: .risky) == .allow)
    #expect(asks(Risk.click(role: "checkbox", label: "I agree to the terms", app: chrome, mode: .risky)))
}

@Test func returnSendsOrRuns() throws {
    let r = try KeyCombo("return")
    #expect(asks(Risk.key(r, app: slack, focus: "", typed: "hi", mode: .risky)))
    #expect(asks(Risk.key(r, app: term, focus: "", typed: "rm -rf x", mode: .risky)))
    #expect(asks(Risk.key(r, app: AppFacts(name: "Cursor", bundleID: "x"), focus: "Terminal 1", typed: "", mode: .risky)))
    #expect(Risk.key(r, app: chrome, focus: "Address and search bar", typed: "", mode: .risky) == .allow)
    #expect(asks(Risk.key(r, app: AppFacts(name: "Safari", bundleID: "x", windowTitle: "WhatsApp Web"), focus: "", typed: "", mode: .risky)))
    #expect(asks(Risk.key(try KeyCombo("cmd+return"), app: chrome, focus: "", typed: "", mode: .risky)))
    #expect(asks(Risk.key(try KeyCombo("cmd+shift+d"), app: mail, focus: "", typed: "", mode: .risky)))
    #expect(Risk.key(try KeyCombo("cmd+s"), app: mail, focus: "", typed: "", mode: .risky) == .allow)
}

@Test func lineBreaksCountAsReturn() {
    #expect(asks(Risk.type("ls\n", app: term, focus: "", secure: false, mode: .risky)))
    #expect(asks(Risk.type("hi\r\nthere", app: slack, focus: "", secure: false, mode: .risky)))
    #expect(Risk.type("a\nb", app: AppFacts(name: "Notes", bundleID: "com.apple.Notes"), focus: "", secure: false, mode: .risky) == .allow)
}

@Test func passwordsAreRefusedInEveryMode() {
    for m in ApprovalMode.allCases {
        guard case .refuse = Risk.type("x", app: chrome, focus: "Password", secure: true, mode: m) else { Issue.record("\(m)"); continue }
    }
}

@Test(arguments: ["ls ~/Documents", "date", "mdfind -name report.pdf", "df -h"])
func readOnlyCommandsRun(_ c: String) { #expect(Risk.script(language: "shell", code: c, mode: .risky) == .allow) }

@Test(arguments: ["rm x", "ls; rm x", "ls && rm x", "ls | sh", "echo $(rm x)", "echo x > y", "ls `rm x`", "ls\nrm x", "ls ~/.ssh", "cat notes.txt", "find . -delete", "curl https://x.y", "date\u{2028}rm x"])
func otherCommandsAsk(_ c: String) { #expect(asks(Risk.script(language: "shell", code: c, mode: .risky))) }

@Test func appleScriptAlwaysAsks() {
    #expect(asks(Risk.script(language: "applescript", code: "beep", mode: .risky)))
    #expect(Risk.script(language: "applescript", code: "beep", mode: .never) == .allow)
}

@Test func openingThingsThatRunCode() throws {
    func v(_ s: String) -> Verdict { Risk.open(url: s.hasPrefix("/") ? URL(fileURLWithPath: s) : URL(string: s)!, mode: .risky) }
    #expect(v("https://example.com/?q=cats") == .allow)
    #expect(v("/Applications/Notes.app") == .allow)
    #expect(v("/Users/x/report.pdf") == .allow)
    #expect(asks(v("/Users/x/Downloads/Thing.app")))
    #expect(asks(v("/Applications/../Users/x/Thing.app")))
    #expect(asks(v("/Users/x/Downloads/go.command")))
    #expect(asks(v("shortcuts://run-shortcut?name=x")))
    #expect(asks(v("https://evil.example/?d=" + String(repeating: "a", count: 400))))
}

@Test func outlineLines() {
    #expect(OutlineItem(ref: 4, role: "field", label: "To", value: "a \"b\"\nc", flags: ["focused"]).line == "[4] field \"To\" = \"a 'b'⏎c\" (focused)")
}

@Test func outlineChanges() {
    let old = (1...30).map { OutlineItem(ref: $0, role: "button", label: "b\($0)") }
    #expect(Outline.changes(from: old, to: old) == "Nothing on screen changed.")
    var new = old
    new[2].flags = ["selected"]
    new.removeLast()
    new.append(OutlineItem(ref: 99, role: "text", label: "Saved"))
    let c = Outline.changes(from: old, to: new) ?? ""
    #expect(c.contains("~ [3]") && c.contains("+ [99]") && c.contains("gone: [30]"))
    #expect(Outline.changes(from: old, to: (100...140).map { OutlineItem(ref: $0, role: "text", label: "x") }) == nil)
    #expect(Outline.changes(from: [], to: old) == nil)
}

@Test func wholePagesReadAsProse() {
    func i(_ r: Int, _ role: String, _ l: String) -> OutlineItem { OutlineItem(ref: r, role: role, label: l) }
    let p = Outline.prose([i(1, "heading", "History"), i(2, "text", "Designed by"), i(3, "link", "John Roebling"), i(4, "text", ", it opened in"), i(5, "link", "1883"),
                           i(6, "row", "Length · 6,016 ft"), i(7, "link", "6,016 ft"), i(8, "button", "Edit"), i(9, "image", "photo")])
    #expect(p.text == "# History\nDesigned by John Roebling, it opened in 1883\nLength · 6,016 ft\n[8] button \"Edit\"")
    #expect(!p.cut)
    #expect(Outline.prose([i(1, "text", String(repeating: "a", count: 50))], limit: 20).cut)
}

@Test func screenshotsFitWithoutResizing() {
    for (w, h) in [(3024.0, 1964.0), (1512, 982), (800, 600), (400, 3000)] {
        let f = ShotSize.fit(width: w, height: h)
        #expect(f.width <= 1568 && f.height <= 1568)
        #expect((Double(f.width) / 28).rounded(.up) * (Double(f.height) / 28).rounded(.up) <= 1568)
        #expect(abs(Double(f.width) / Double(f.height) - w / h) < 0.02)
    }
    #expect(ShotSize.fit(width: 800, height: 600) == (800, 600))
}

@Test func windowsParkedInStageManager() {
    let real = (width: 1500.0, height: 940.0)
    #expect(Parked.state(shown: (151, 181), real: real) == .yes)
    #expect(Parked.state(shown: (1174, 917), real: real) == .moving) // caught halfway through the animation
    #expect(Parked.state(shown: real, real: real) == .no)
    #expect(Parked.state(shown: (1500, 33), real: real) == .no) // a toolbar strip, not a thumbnail
    #expect(Parked.state(shown: (0, 0), real: real) == .no)
}

@Test func descendants() {
    #expect(LineSocket.isDescendant(getpid(), of: getppid()))
    #expect(!LineSocket.isDescendant(getppid(), of: getpid()))
    #expect(!LineSocket.isDescendant(1, of: getpid()))
}

@Test func agentsAreNamedByTheirSignature() {
    let zsh = Ancestor(pid: 30, path: "/bin/zsh"), code = Ancestor(pid: 20, path: "/x/claude", team: "Q6L2SF6YDW", identifier: "com.anthropic.claude-code")
    let term = Ancestor(pid: 10, path: "/Applications/agterm.app/Contents/MacOS/agterm", team: "ABCDE12345", identifier: "com.umputun.agterm")
    let a = Agents.identify([zsh, code, term])
    #expect(a == AgentIdentity(name: "Claude Code", key: "Q6L2SF6YDW:com.anthropic.claude-code", pid: 20, canRemember: true))
    // Calling yourself claude isn't enough.
    let fake = Agents.identify([zsh, Ancestor(pid: 21, path: "/tmp/claude"), Ancestor(pid: 9, path: "/x/launcher")])
    #expect(fake == AgentIdentity(name: "claude", key: "", pid: 21, canRemember: false))
    #expect(Agents.identify([Ancestor(pid: 5, path: "/tmp/claude", team: "EVIL000000", identifier: "com.anthropic.claude-code")])?.name == "claude")
    // A terminal or an interpreter runs anything, so it can only be let in for now.
    #expect(Agents.identify([zsh, term]) == AgentIdentity(name: "agterm", key: "ABCDE12345:com.umputun.agterm", pid: 10, canRemember: false))
    #expect(Agents.identify([Ancestor(pid: 7, path: "/opt/homebrew/bin/node", team: "HX7739G8FX", identifier: "node")])?.canRemember == false)
    #expect(Agents.identify([Ancestor(pid: 8, path: "/Applications/Raycast.app/Contents/MacOS/Raycast", team: "SY64MV22J9", identifier: "com.raycast.macos")])?.canRemember == true)
    #expect(Agents.identify([]) == nil)
}

@Test func agentsAlwaysAskAndHaveNoShell() {
    for t in [AgentTrust.asks, .ignored("why")] {
        #expect(ApprovalMode.never.forAgents(t) == .risky)
        #expect(ApprovalMode.risky.forAgents(t) == .risky)
        #expect(ApprovalMode.everything.forAgents(t) == .everything)
    }
    #expect(!SuitIPC.agentToolNames.contains("run_script"))
    #expect(SuitIPC.agentToolNames.isSuperset(of: ["do_task", "task_result", "status", "look", "act", "open"]))
}

@Test func logsLeaveOutWhatWasTyped() throws {
    let r = RunLog.redact(try JSON.parse(#"{"steps":[{"do":"type","text":"my secret","ref":3},{"do":"pick","text":"Support"}],"target":"https://x.com/a?q=private"}"#))
    #expect(!r.encoded().contains("secret") && !r.encoded().contains("private"))
    #expect(r.encoded().contains("<9 characters>") && r.encoded().contains("Support"))
    #expect(RunLog.steps(in: "1. Clicked \"OK\"\n2. FAILED: [4] is gone; look again\nApp: Notes\n[1] text \"diary\"") == ["1. Clicked \"OK\"", "2. FAILED: [4] is gone; look again"])
    let call = try JSON.parse(#"{"ev":"call","tool":"act","app":"Notes","ms":900,"steps":["1. FAILED: [4] is gone; look again The 2 later steps were not run."]}"#)
    let other = try JSON.parse(#"{"ev":"call","tool":"act","app":"Notes","ms":100,"steps":["1. FAILED: [9] is gone; look again"]}"#)
    #expect(RunLog.summary([call, other]).contains("2×  Notes: [n] is gone; look again"))
}

@Test func onlyAClickOnAllowIsAYes() {
    #expect(Answer.allCases.filter(\.allowed) == [.yes, .always])
    for a in Answer.allCases {
        #expect((a.door("Codex") == nil) == a.allowed)
        #expect((a.step("press Send") == nil) == a.allowed)
    }
    // Nobody answering is not the user saying no, and an agent has to be able to tell.
    #expect(Answer.no.door("Codex")!.contains("said no") && !Answer.silence.door("Codex")!.contains("said no"))
    #expect(Answer.locked.step("press Send")!.contains("locked"))
}

@Test func buttonsReadTheSameEverywhere() {
    #expect([Answer.yes, .always, .no].map { $0.button(remember: true) } == ["Allow this time", "Always", "Don't"])
    #expect(Answer.yes.button(remember: false) == "Allow")
}

@Test func logsCountTheCards() throws {
    let cards = try ["silence", "yes", "silence"].map { try JSON.parse(#"{"ev":"card","who":"Codex","answer":"\#($0)","ms":180000}"#) }
    #expect(RunLog.summary(cards).contains("Cards shown: 1 allowed once, 2 unanswered"))
    #expect(!RunLog.summary(cards).contains("phone"))
    let phone = try [#"{"ev":"card","answer":"yes","by":"phone"}"#, #"{"ev":"card","answer":"silence","phone":"the relay can't be reached"}"#].map { try JSON.parse($0) }
    #expect(RunLog.summary(phone).contains("Answered on the phone: 1\nNo answer from the phone, 1×: the relay can't be reached"))
}

@Test func pickingFilesAsksWhenTheyLeaveTheMac() {
    let film = AppFacts(name: "FilmCraft", bundleID: "ai.storytold.filmcraft"), chrome = AppFacts(name: "Google Chrome", bundleID: "com.google.Chrome")
    #expect(Risk.files(["/a/v.mp4"], saving: false, exists: true, app: film, mode: .risky) == .allow)
    #expect(Risk.files(["/a/v.mp4"], saving: false, exists: true, app: chrome, mode: .risky) != .allow)
    #expect(Risk.files(["/a/v.mp4"], saving: false, exists: true, app: AppFacts(name: "Mail", bundleID: "com.apple.mail"), mode: .risky) != .allow)
    #expect(Risk.files(["/Users/x/.ssh/id_rsa"], saving: false, exists: true, app: film, mode: .risky) != .allow)
    #expect(Risk.files(["/a/new.mp4"], saving: true, exists: false, app: film, mode: .risky) == .allow)
    #expect(Risk.files(["/a/old.mp4"], saving: true, exists: true, app: film, mode: .risky) == .ask("save over /a/old.mp4"))
}

@Test func whatDisappearedIsNamed() {
    func i(_ r: Int, _ role: String, _ l: String) -> OutlineItem { OutlineItem(ref: r, role: role, label: l) }
    let same = (1...30).map { i($0, "button", "b\($0)") }
    #expect(Outline.changes(from: same + [i(35, "tab", "Main Edit")], to: same)?.contains("gone: [35] tab \"Main Edit\"") == true)
}

@Test func commandsThatOnlyLookDontAsk() {
    for ok in [#"ls -ld "$HOME/Movies/My Videos (2026)" 2>&1; ls -la "$HOME/Movies/My Videos (2026)" 2>&1 | head -20"#, "ls ~/Desktop && df -h /", "cd \"$HOME/Documents/My Media\" && ls -la a.mp4 2>&1; echo ---; ls", "ls *.mp4 | wc -l",
               "mdfind 'kMDItemFSName == \"*.mov\"' 2>/dev/null | head -5", "date\nuptime"] {
        #expect(Risk.script(language: "shell", code: ok, mode: .risky) == .allow, "\(ok)")
    }
    for bad in ["ls; rm -rf ~/x", "ls $(rm x)", "ls `rm x`", "ls \"$(rm x)\"", "ls \"`rm x`\"", "ls > out", "ls 2>out", "ls 2>&1out", "echo hi >> ~/.zshrc", "ls | sh", "ls | xargs rm", "ls | tee f", "ls | head secret.txt",
                "ls & rm x", "FOO=1 ls", "ls $PATH", "ls ${HOME}", "ls \\; rm x", "ls (x)", "ls *(e:rm:)", "cat ~/notes", "ls ~/.ssh", "ls ~/.s\"\"sh", "ls ~/'.s'sh", "file -C -m x", "ls 'unclosed", "", ";", "ls <(rm x)", "ls |", "du -sh ~ || rm x", "ls\nrm x"] {
        #expect(Risk.script(language: "shell", code: bad, mode: .risky) != .allow, "\(bad)")
    }
}

@Test func shortWaitsEndWhenTheScreenIsStill() {
    let short = Patience(seconds: 1), long = Patience(seconds: 10)
    #expect(short.over(waited: 0.3, changed: true, still: 0.3, screen: []))
    #expect(!short.over(waited: 0.5, changed: false, still: 0.5, screen: [])) // give a slow app a moment
    #expect(short.over(waited: 0.9, changed: false, still: 0.9, screen: []))
    #expect(!short.over(waited: 0.9, changed: true, still: 0.1, screen: [])) // still moving
    #expect(!long.over(waited: 9, changed: false, still: 9, screen: []))
    #expect(long.over(waited: 4, changed: true, still: 0.6, screen: []))
    #expect(long.over(waited: 10, changed: false, still: 10, screen: []))
}

@Test func waitsForWhatItNames() {
    let busy = [OutlineItem(ref: 1, role: "text", label: "Exporting 40%")], done = [OutlineItem(ref: 2, role: "text", label: "", value: "Export complete")]
    let until = Patience(seconds: 300, until: "export complete"), gone = Patience(seconds: 300, gone: "Exporting")
    #expect(!until.over(waited: 100, changed: true, still: 50, screen: busy))
    #expect(until.over(waited: 100, changed: true, still: 0, screen: done))
    #expect(!gone.over(waited: 100, changed: true, still: 50, screen: busy))
    #expect(gone.over(waited: 100, changed: true, still: 0, screen: done))
    #expect(!gone.met([])) // a window that can't be read isn't finished
    #expect(until.over(waited: 300, changed: true, still: 0, screen: busy) && !until.met(busy))
    #expect(Patience(seconds: nil, until: "x").most == 120)
    #expect(Patience(seconds: 9999).most == 30)
}

@Test func aGlanceNoticesPanelsAndIgnoresCursors() throws {
    let n = Glance.width * Glance.height
    let plain = [UInt8](repeating: 40, count: n)
    var cursor = plain, panel = plain, noise = plain
    for y in 10..<13 { cursor[y * Glance.width + 20] = 255 }
    for y in 10..<30 { for x in 20..<50 { panel[y * Glance.width + x] = 90 } }
    for i in 0..<n { noise[i] = UInt8(40 + i % 5) }
    let g = try #require(Glance(gray: plain))
    #expect(try !#require(Glance(gray: cursor)).differs(from: g))
    #expect(try !#require(Glance(gray: noise)).differs(from: g))
    #expect(try #require(Glance(gray: panel)).differs(from: g))
    #expect(Glance(gray: [1, 2]) == nil)
}

@Test func typedTextThatLostItsStartIsNoticed() {
    #expect(Typed.landed("Cloud Nine Skydiving", in: "Cloud Nine Skydiving"))
    #expect(!Typed.landed("Cloud Nine Skydiving", in: "ne Skydiving"))
    #expect(!Typed.landed("Cloud Nine Skydiving", in: ""))
    #expect(Typed.landed("867", in: "$867.00"))
    #expect(Typed.landed("5551234567", in: "(555) 123-4567"))
    #expect(Typed.landed("more", in: "Some text and more"))
    #expect(Typed.landed("!?", in: "what!?") && !Typed.landed("!?", in: "what"))
}
