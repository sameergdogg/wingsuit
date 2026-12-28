import CryptoKit
import Foundation

/// One card as it goes to the phone. An answer only counts for exactly this text and this `ref`.
public struct RelayAsk: Sendable, Equatable {
    public let ref: String, title: String, detail: String
    /// The card's own buttons.
    public let options: [Answer]
    let remember: Bool

    /// What the server takes, in UTF-16 units. A longer text would come back changed, and nobody should say yes to
    /// a step they can only see part of.
    static let titleLimit = 200, detailLimit = 4000

    /// Nil when the step is too long to show whole.
    public init?(who: String, what: String, remember: Bool) {
        let blank = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{feff}"))
        let card = "\(who) wants to \(what)".trimmingCharacters(in: blank)
        let first = card.prefix { !$0.isNewline }
        let title: String, detail: String
        if first.utf16.count <= Self.titleLimit {
            title = first.trimmingCharacters(in: blank)
            detail = String(card.dropFirst(first.count + 1))
        } else {
            var cut = String(first.prefix(Self.titleLimit - 1))
            while cut.utf16.count >= Self.titleLimit { cut.removeLast() }
            title = cut + "…"
            detail = card
        }
        guard detail.utf16.count <= Self.detailLimit else { return nil }
        // Fresh for every card, so an old yes can't be used again.
        self.init(ref: Relay.base64url(Data((0..<32).map { _ in UInt8.random(in: .min ... .max) })), title: title, detail: detail, remember: remember)
    }

    init(ref: String, title: String, detail: String, remember: Bool) {
        self.ref = ref
        self.title = title
        self.detail = detail
        self.remember = remember
        options = remember ? [.yes, .always, .no] : [.yes, .no]
    }

    public func body(mac: String, minutes: Int, shot: Data? = nil) -> JSON {
        var o: [String: JSON] = [
            "agent": "Wingsuit", "mac": .string(mac), "kind": "permission", "title": .string(title), "detail": .string(detail), "faceId": true,
            "options": .array(options.map { ["id": .string($0.rawValue), "label": .string($0.button(remember: remember))] }),
            "ref": .string(ref), "minutes": .number(Double(minutes)),
        ]
        if let shot { o["shot"] = .string(shot.base64EncodedString()) }
        return .object(o)
    }

    public enum Heard: Equatable, Sendable {
        case waiting
        case answer(Answer)
        /// The question is over and this is why it counts as no answer.
        case nothing(String)
    }

    /// Reads the server's reply. The server is never believed about a yes: only a signature by one of the user's own devices makes one.
    func hear(_ reply: JSON, owners: [P256.Signing.PublicKey]) -> Heard {
        switch reply["state"]?.string {
        case "waiting", "working": return .waiting
        case "answered":
            guard let choice = reply["answer"]?["choice"]?.string.flatMap(Answer.init), options.contains(choice) else { return .nothing("the relay sent an answer the card didn't offer") }
            if choice == .no { return .answer(.no) }
            guard let raw = reply["answer"]?["sig"]?.string.flatMap(Relay.unbase64url), let sig = try? P256.Signing.ECDSASignature(rawRepresentation: raw),
                owners.contains(where: { $0.isValidSignature(sig, for: Data(signed(choice).utf8)) }) else { return .nothing("the relay said yes without the phone's signature for this step") }
            return .answer(choice)
        case let other: return .nothing("the relay closed the question (\(OutlineItem.clean(other ?? "no state", 40)))")
        }
    }

    /// What the phone signs.
    func signed(_ choice: Answer) -> String {
        let shown = SHA256.hash(data: Data((title + "\n" + detail).utf8)).map { String(format: "%02x", $0) }.joined()
        return "answer|\(ref)|\(choice.rawValue)|\(shown)"
    }
}

/// A second place to answer a card: a small server on this Mac that passes it on to the user's phone. Off unless an
/// administrator has set it up.
public struct Relay: Sendable {
    public static let settings = "/Library/Application Support/Wingsuit/relay.json"
    /// How long a card stays up once the phone has it, which may be in a pocket.
    public static let minutes = 60

    let url: URL
    let owners: [P256.Signing.PublicKey]

    public enum Setup: Sendable {
        case off, ready(Relay)
        /// It is set up, but in a way that can't be trusted or doesn't work yet.
        case ignored(String)
    }

    /// Read again for every card, so pairing a phone needs no restart.
    public static func setup() -> Setup {
        var path = settings
        #if DEBUG
        path = ProcessInfo.processInfo.environment["WINGSUIT_RELAY"] ?? path
        #endif
        var s = stat()
        if lstat(path, &s) != 0, errno == ENOENT { return .off }
        do {
            let (url, keyFile) = try place(read(path))
            return .ready(Relay(url: url, owners: try keys(read(keyFile))))
        } catch { return .ignored("\(error)") }
    }

    private static func read(_ path: String) throws -> JSON { try AdminOnly.read(path, anyOwner: "WINGSUIT_RELAY_ANY_OWNER") }

    static func place(_ j: JSON) throws -> (url: URL, keyFile: String) {
        guard let raw = j["url"]?.string, let c = URLComponents(string: raw), let url = c.url, ["http", "https"].contains(c.scheme?.lowercased()), c.user == nil, c.password == nil, c.query == nil, c.fragment == nil,
            ["127.0.0.1", "localhost", "::1", "[::1]"].contains(c.host?.lowercased()) else { throw SuitError("the relay's url has to be http or https on this Mac, such as http://127.0.0.1:8420") }
        guard let file = j["keyFile"]?.string else { throw SuitError("the relay's settings name no keyFile") }
        return (url, file)
    }

    /// The phone's key, and the one of a second device if the file names one. A second key that can't be read is an error:
    /// leaving it out quietly would make that device's answers fail for no reason anyone can see.
    static func keys(_ j: JSON) throws -> [P256.Signing.PublicKey] {
        try [key(j)] + (j["companion"].map { [try key($0)] } ?? [])
    }

    static func key(_ j: JSON) throws -> P256.Signing.PublicKey {
        guard let d = j["owner"]?.string.flatMap(unbase64url), let k = try? P256.Signing.PublicKey(x963Representation: d) else { throw SuitError("the relay's keyFile holds no usable key") }
        return k
    }

    static func base64url(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func unbase64url(_ s: String) -> Data? {
        guard s.utf8.allSatisfy({ $0 < 128 && (isalnum(Int32($0)) != 0 || $0 == 0x2D || $0 == 0x5F) }) else { return nil }
        let t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return Data(base64Encoded: t + String(repeating: "=", count: (4 - t.count % 4) % 4))
    }

    // MARK: talking to it

    /// Straight to this Mac: no proxy, no cookies, and no following it to somewhere else.
    private static let session: URLSession = {
        final class Stay: NSObject, URLSessionTaskDelegate {
            func urlSession(_: URLSession, task _: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse, newRequest _: URLRequest) async -> URLRequest? { nil }
        }
        let c = URLSessionConfiguration.ephemeral
        c.connectionProxyDictionary = [:]
        c.httpShouldSetCookies = false
        c.urlCache = nil
        return URLSession(configuration: c, delegate: Stay(), delegateQueue: nil)
    }()

    private func call(_ method: String, _ path: String, query: [URLQueryItem] = [], body: JSON? = nil, timeout: Double) async throws -> (status: Int, reply: JSON) {
        let place = url.appending(path: path)
        var r = URLRequest(url: query.isEmpty ? place : place.appending(queryItems: query), timeoutInterval: timeout)
        r.httpMethod = method
        r.setValue("1", forHTTPHeaderField: "x-mini") // a web page can't send this one
        if let body {
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.httpBody = Data(body.encoded().utf8)
        }
        let (d, response) = try await Self.session.data(for: r)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, (try? JSON.parse(d)) ?? .null)
    }

    /// Puts the question on the phone and returns the server's id for it.
    public func send(_ ask: RelayAsk, mac: String, shot: Data?) async throws -> String {
        let (status, reply) = try await call("POST", "agent/ask", body: ask.body(mac: mac, minutes: Self.minutes, shot: shot), timeout: 10)
        guard status == 200, let id = reply["id"]?.string, !id.isEmpty else { throw SuitError(OutlineItem.clean(reply["error"]?.string ?? "the relay answered with status \(status)", 200)) }
        return id
    }

    /// Waits up to 45 s for an answer. Throws when the server can't be reached, which may pass.
    public func hear(_ id: String, _ ask: RelayAsk) async throws -> RelayAsk.Heard {
        let (status, reply) = try await call("GET", "agent/ask", query: [.init(name: "id", value: id), .init(name: "wait", value: "45")], timeout: 60)
        if status == 404 { return .nothing("the relay no longer knows the question") }
        guard status == 200 else { throw SuitError("the relay answered with status \(status)") }
        return ask.hear(reply, owners: owners)
    }

    /// Takes the question off the phone.
    public func cancel(_ id: String) async {
        _ = try? await call("POST", "agent/ask/cancel", body: ["id": .string(id)], timeout: 5)
    }
}
