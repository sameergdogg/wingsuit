import Foundation
import Testing
@testable import SuitCore

@Test func trustedAgentsDontAskUnlessEveryStepDoes() {
    #expect(ApprovalMode.risky.forAgents(.trusted) == .never)
    #expect(ApprovalMode.never.forAgents(.trusted) == .never)
    #expect(ApprovalMode.everything.forAgents(.trusted) == .everything)
    // A password field stays closed, whoever is trusted.
    let mail = AppFacts(name: "Mail", bundleID: "com.apple.mail")
    guard case .refuse = Risk.type("x", app: mail, focus: "", secure: true, mode: .never) else { Issue.record("typed into a password field"); return }
}

/// An agent works as the user, so a file the user can write must never switch the questions off.
@Test func onlyAnAdministratorCanTrustAgents() throws {
    func ignored(_ t: AgentTrust, _ why: String) -> Bool { if case .ignored(let w) = t { why.isEmpty || w.contains(why) } else { false } }
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("trust-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    // The temporary folder is reached through a link; the check wants the plain path.
    let real = String(cString: realpath(dir.path, nil)), file = real + "/agents.json"
    #expect(AgentTrust.setup(file) == .asks)
    try Data(#"{ "ask": "never" }"#.utf8).write(to: URL(fileURLWithPath: file))
    #expect(ignored(AgentTrust.setup(file), "belongs to the user"))
    try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: file)
    #expect(ignored(AgentTrust.setup(file), "belongs to the user"))
    let link = real + "/link.json"
    try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "/private/etc/hosts")
    #expect(ignored(AgentTrust.setup(link), ""))
    #expect(ignored(AgentTrust.setup("/private/etc/hosts"), "can't be read")) // an administrator's, but no settings
    #expect(ignored(AgentTrust.setup(real), "")) // a folder

    // What the file says, with the ownership rule out of the way.
    setenv("WINGSUIT_AGENTS_ANY_OWNER", "1", 1)
    defer { unsetenv("WINGSUIT_AGENTS_ANY_OWNER") }
    func says(_ s: String) throws -> AgentTrust {
        try? FileManager.default.removeItem(atPath: file)
        try Data(s.utf8).write(to: URL(fileURLWithPath: file))
        return AgentTrust.setup(file)
    }
    #expect(try says(#"{ "ask": "never" }"#) == .trusted)
    for s in [#"{ "ask": "always" }"#, #"{ "ask": true }"#, "{}", "[]", "", "never"] { #expect(ignored(try says(s), "")) }
}
