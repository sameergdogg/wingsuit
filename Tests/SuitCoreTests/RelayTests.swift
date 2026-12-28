import CryptoKit
import Foundation
import Testing
@testable import SuitCore

private let phone = P256.Signing.PrivateKey()

private func sign(_ text: String, _ key: P256.Signing.PrivateKey = phone) throws -> String { Relay.base64url(try key.signature(for: Data(text.utf8)).rawRepresentation) }

private func answered(_ choice: String, _ sig: String? = nil) -> JSON {
    var a: [String: JSON] = ["choice": .string(choice)]
    if let sig { a["sig"] = .string(sig) }
    return ["state": "answered", "answer": .object(a)]
}

private func isNothing(_ h: RelayAsk.Heard) -> Bool { if case .nothing = h { return true }; return false }

@Test func aQuestionSaysWhatTheCardSays() throws {
    let a = try #require(RelayAsk(who: "Codex", what: "click “Send” in Mail", remember: false))
    #expect(a.title == "Codex wants to click “Send” in Mail" && a.detail == "")
    let b = a.body(mac: "Studio", minutes: 60, shot: Data([255, 216]))
    #expect(b["kind"]?.string == "permission" && b["faceId"]?.bool == true && b["ref"]?.string == a.ref && b["minutes"]?.int == 60 && b["mac"]?.string == "Studio" && b["shot"]?.string == "/9g=")
    #expect(b["options"] == [["id": "yes", "label": "Allow"], ["id": "no", "label": "Don't"]])
    #expect(a.body(mac: "Studio", minutes: 60)["shot"] == nil)
    // Always is only there when the card has it.
    #expect(RelayAsk(who: "Codex", what: "use your Mac", remember: true)?.body(mac: "x", minutes: 60)["options"] == [["id": "yes", "label": "Allow this time"], ["id": "always", "label": "Always"], ["id": "no", "label": "Don't"]])
    #expect(a.ref.count == 43 && a.ref != RelayAsk(who: "Codex", what: "click “Send” in Mail", remember: false)?.ref)
}

@Test func longStepsAreShownWholeOrNotAtAll() throws {
    let script = try #require(RelayAsk(who: "Claude", what: "run this shell command:\nrm -rf ~/x\nls", remember: false))
    #expect(script.title == "Claude wants to run this shell command:" && script.detail == "rm -rf ~/x\nls")
    let message = "send a message in Slack: “" + String(repeating: "😀", count: 300) + "”"
    let long = try #require(RelayAsk(who: "Claude", what: message, remember: false))
    #expect(long.title.utf16.count <= 200 && long.title.hasSuffix("…") && long.detail == "Claude wants to " + message)
    #expect(RelayAsk(who: "Claude", what: "run this shell command:\n" + String(repeating: "a", count: 4000), remember: false) != nil)
    #expect(RelayAsk(who: "Claude", what: "run this shell command:\n" + String(repeating: "a", count: 4001), remember: false) == nil)
}

@Test func onlyThePhonesSignatureMakesAYes() throws {
    let a = try #require(RelayAsk(who: "Codex", what: "use your Mac", remember: true)), owner = phone.publicKey
    #expect(a.hear(answered("yes", try sign(a.signed(.yes))), owners: [owner]) == .answer(.yes))
    #expect(a.hear(answered("always", try sign(a.signed(.always))), owners: [owner]) == .answer(.always))
    #expect(a.hear(answered("no"), owners: [owner]) == .answer(.no))
    #expect(a.hear(["state": "waiting"], owners: [owner]) == .waiting)

    let good = try sign(a.signed(.yes))
    var bad = [answered("yes"), answered("yes", ""), answered("yes", "nonsense!"), answered("yes", String(good.dropLast())), answered("yes", good + "AA"), answered("yes", good + "=")]
    bad.append(answered("yes", try sign(a.signed(.yes), P256.Signing.PrivateKey()))) // somebody else's key
    bad.append(answered("always", good)) // a yes to once isn't one to always
    let other = try #require(RelayAsk(who: "Codex", what: "use your Mac", remember: true)) // same words, other card
    bad.append(answered("yes", try sign(other.signed(.yes))))
    bad.append(answered("yes", try sign(RelayAsk(ref: a.ref, title: "Codex wants to delete your mail", detail: a.detail, remember: true).signed(.yes))))
    bad.append(answered("yes", try sign(RelayAsk(ref: a.ref, title: a.title, detail: "and more", remember: true).signed(.yes))))
    bad += [answered("reply", good), answered("silence"), answered("YES", good), ["state": "answered"], ["state": "done", "answer": ["choice": "yes", "sig": .string(good)]], ["state": "expired"], ["state": "cancelled"], [:], .null, "yes"]
    for b in bad { #expect(isNothing(a.hear(b, owners: [owner])), "\(b)") }
}

@Test func alwaysHasToBeOffered() throws {
    let a = try #require(RelayAsk(who: "Codex", what: "click “Send” in Mail", remember: false))
    #expect(isNothing(a.hear(answered("always", try sign(a.signed(.always))), owners: [phone.publicKey])))
}

/// Made with WebCrypto in Node, so both ends agree on every byte.
@Test func signaturesFromElsewhereCheckOut() throws {
    let owner = try Relay.key(["owner": "BMhVmlgzTILaALfKXetpWyc0LlOqidsNQBtz2MXUrI9LVoMH86n2XaU5CZQZhzgjssVMtAh1lc5OUWT3HwHVaLE"])
    let sig = "6ICNC-u0MQRtPSlcabRsjhwLZ7A36PyJazoN4HKdqVtFDKM_sDqDAAJoIa1Sp-XVuqQaokR7LQJJOUjdlIQxpQ"
    let a = RelayAsk(ref: "q3Zt-example_ref", title: "Codex wants to click “Send” in Mail", detail: "première ligne\n第二行", remember: false)
    #expect(a.signed(.yes) == "answer|q3Zt-example_ref|yes|057dd6591dc7aa472e971b18a572d049978cac65dc9be80375f03a90a7ff4ac4")
    #expect(a.hear(answered("yes", sig), owners: [owner]) == .answer(.yes))
}

/// The user's own Mac can answer as well as the phone, with a key of its own.
@Test func aSecondDeviceCanAnswerToo() throws {
    let mac = P256.Signing.PrivateKey(), a = try #require(RelayAsk(who: "Codex", what: "click “Send” in Mail", remember: false))
    func file(_ k: P256.Signing.PrivateKey) -> JSON { ["owner": .string(Relay.base64url(k.publicKey.x963Representation))] }
    let sig = Relay.base64url(try mac.signature(for: Data(a.signed(.yes).utf8)).rawRepresentation)
    guard case .object(var both) = file(phone) else { return }
    #expect(isNothing(a.hear(answered("yes", sig), owners: try Relay.keys(.object(both)))))
    both["companion"] = file(mac)
    let owners = try Relay.keys(.object(both))
    #expect(owners.count == 2 && a.hear(answered("yes", sig), owners: owners) == .answer(.yes))
    #expect(a.hear(answered("yes", try sign(a.signed(.yes))), owners: owners) == .answer(.yes))
    both["companion"] = ["owner": "AAAA"]
    #expect(throws: SuitError.self) { try Relay.keys(.object(both)) }
}

@Test func theRelayIsOnThisMac() throws {
    for ok in ["http://127.0.0.1:8420", "https://localhost:9000/", "http://[::1]:8420", "http://127.0.0.1:8420/base"] {
        #expect(try Relay.place(["url": .string(ok), "keyFile": "/k.json"]).url.absoluteString == ok)
    }
    for bad in ["http://192.168.1.4:8420", "http://127.0.0.1.example.com", "http://127.0.0.1:80@example.com/", "http://me@127.0.0.1", "ftp://127.0.0.1", "file:///etc/hosts", "127.0.0.1:8420", "http://0.0.0.0:1", "http://localhost.:1", "http://127.0.0.1/?a=b", ""] {
        #expect(throws: SuitError.self, "\(bad)") { try Relay.place(["url": .string(bad), "keyFile": "/k.json"]) }
    }
    #expect(throws: SuitError.self) { try Relay.place(["url": "http://127.0.0.1:1"]) }
    #expect(throws: SuitError.self) { try Relay.key(["owner": "AAAA"]) }
    #expect(throws: SuitError.self) { try Relay.key([:]) }
}

@Test func aFileTheUserCanChangeProvesNothing() throws {
    #expect(AdminOnly.problem("/private/etc/hosts") == nil)
    #expect(AdminOnly.problem("/etc/hosts")!.contains("/etc isn't a plain folder")) // a link
    #expect(AdminOnly.problem("/private/etc")!.contains("isn't a plain file"))
    #expect(AdminOnly.problem("/private/etc/no-such-file")!.contains("doesn't exist"))
    #expect(AdminOnly.problem("/private/etc/../etc/hosts") != nil && AdminOnly.problem("etc/hosts") != nil && AdminOnly.problem("/private//etc/hosts") != nil)
    #expect(AdminOnly.problem("/private/tmp/x.json")!.contains("everyone can change /private/tmp"))

    let dir = Paths.home.appendingPathComponent("Library/Caches/wingsuit-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let mine = dir.appendingPathComponent("phone.json").path
    FileManager.default.createFile(atPath: mine, contents: Data("{}".utf8), attributes: [.posixPermissions: 0o400])
    #expect(AdminOnly.problem(mine)!.contains("belongs to the user")) // read-only doesn't help: its owner can change that
    #expect(AdminOnly.canChange(mine) && !AdminOnly.canChange("/private/etc/hosts") && !AdminOnly.canChange("/Library"))
}

@Test func aWaitingCallSaysHowToComeBack() {
    let card = SuitIPC.stillWaiting(.card("Codex wants to click “Send” in Mail"), id: "ab12cd")
    #expect(card.contains("phone") && card.contains("click “Send” in Mail") && card.contains("task_result with id ab12cd") && card.contains("hasn't been done"))
    #expect(SuitIPC.stillWaiting(.turn, id: "x").contains("its turn") && SuitIPC.stillWaiting(.working, id: "x").contains("still working"))
    #expect(SuitIPC.ok(id: 1, ToolReply("…", held: "ab12cd"))["held"]?.string == "ab12cd" && SuitIPC.ok(id: 1, ToolReply("done"))["held"] == nil)
}
