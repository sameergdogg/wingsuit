import Foundation

/// How much Wingsuit checks with the user. Chosen in the menu, never by the model.
public enum ApprovalMode: String, CaseIterable, Sendable {
    case risky, everything, never

    /// "Nothing" is the user's choice for what they ask Wingsuit themselves. An outside agent still has to ask, unless an
    /// administrator trusts the agents on this Mac. "Every step" holds for agents either way.
    public func forAgents(_ trust: AgentTrust) -> ApprovalMode { self == .everything ? self : trust == .trusted ? .never : .risky }
}

public enum Verdict: Equatable, Sendable {
    case allow
    /// The user has to press Allow first. The text completes "Claude wants to …".
    case ask(String)
    case refuse(String)
}

/// How a card ended. Only a click on Allow is a yes. A card nobody answered isn't one, but it isn't the
/// user's no either, and saying so would make an agent give up for good on somebody who was getting coffee.
public enum Answer: String, Sendable, CaseIterable {
    case no, yes, always
    case silence, locked

    public var allowed: Bool { self == .yes || self == .always }

    /// The words on its button, on the card and on the phone.
    public func button(remember: Bool) -> String {
        switch self {
        case .yes: remember ? "Allow this time" : "Allow"
        case .always: "Always"
        default: "Don't"
        }
    }

    public static let lockedText = "The Mac's screen is locked, so nobody can press Allow and no app can be used. Tell the user, and try again once they have unlocked it."

    /// What to tell an agent that was not let in, or nil if it was.
    public func door(_ agent: String) -> String? {
        switch self {
        case .yes, .always: nil
        case .no: "The user said no to letting \(agent) use the Mac. Don't try again unless they ask for it."
        case .silence: "Nobody answered the card asking to let \(agent) use the Mac, so it closed. That isn't a no: the user may be away. Tell them you need it, and try again when they are back."
        case .locked: Self.lockedText
        }
    }

    /// What to tell Claude about a step that needed a yes, or nil if it got one.
    public func step(_ what: String) -> String? {
        switch self {
        case .yes, .always: nil
        case .no: "The user declined: \(what). Stop here and ask what they'd like instead."
        case .silence: "Nobody answered the card for this step: \(what). It was not done. Stop here and say what is waiting for their OK."
        case .locked: Self.lockedText
        }
    }
}

/// The app an action lands in.
public struct AppFacts: Sendable, Equatable {
    public var name: String
    public var bundleID: String
    public var windowTitle: String
    public init(name: String, bundleID: String, windowTitle: String = "") {
        self.name = name
        self.bundleID = bundleID
        self.windowTitle = windowTitle
    }
}

/// The rules for what needs a yes. They run in the app, on what the action really is (the control's own
/// label, the real key, the real command), so text on a web page can't talk its way past them the way it
/// could talk a model round. They catch the common irreversible actions, not every possible one.
public enum Risk {
    // MARK: clicks

    /// Whole words or phrases on a control that send, spend, delete, or change who has access.
    static let riskyPhrases: [String] = [
        "send", "send now", "reply all", "post", "publish", "tweet", "submit", "delete", "remove", "erase", "trash", "empty trash", "discard",
        "don't save", "don’t save", "revert", "replace", "overwrite", "buy", "purchase", "pay", "place order", "order now", "checkout", "check out",
        "subscribe", "unsubscribe", "donate", "transfer", "withdraw", "deposit", "sell", "trade", "bid", "confirm", "approve", "authorize", "accept", "agree",
        "log out", "sign out", "shut down", "restart", "install", "uninstall", "reset", "block", "leave", "merge", "deploy", "release",
        "call", "invite", "grant", "allow", "book", "reserve", "deactivate", "disable", "cancel subscription", "cancel order", "force quit", "schedule send",
    ]

    /// Roles where the label says what a click does. A mailbox row called "Trash" just opens it.
    static let actionRoles: Set<String> = ["button", "link", "menu item", "menu button", "popup", "checkbox", "switch", "radio", "tab", "group", "image", "point"]

    public static func click(role: String, label: String, app: AppFacts, mode: ApprovalMode) -> Verdict {
        let what = "click “\(OutlineItem.clean(label.isEmpty ? role : label, 80))” in \(app.name)"
        if mode == .never { return .allow }
        if mode == .everything { return .ask(what) }
        if app.bundleID == "com.apple.calculator" { return .allow }
        // Ticking "Send me a copy" sends nothing; ticking "I agree" or "Allow" does commit to something.
        let phrases = toggles.contains(role) ? consentPhrases : riskyPhrases
        guard actionRoles.contains(role), riskyPhrase(in: label, from: phrases, maxWords: role == "link" || role == "group" ? 4 : 8) != nil else { return .allow }
        return .ask(what)
    }

    static let toggles: Set<String> = ["checkbox", "switch", "radio", "tab", "popup"]
    static let consentPhrases = ["agree", "accept", "allow", "authorize", "grant", "consent"]

    static func riskyPhrase(in label: String, from phrases: [String], maxWords: Int) -> String? {
        let words = label.lowercased().split { !($0.isLetter || $0.isNumber || $0 == "'" || $0 == "’") }.map(String.init)
        guard !words.isEmpty, words.count <= maxWords else { return nil }
        let padded = " " + words.joined(separator: " ") + " "
        return phrases.first { padded.contains(" \($0) ") }
    }

    // MARK: keyboard

    static let terminals: Set<String> = [
        "com.apple.terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "com.umputun.agterm", "dev.warp.warp-stable", "net.kovidgoyal.kitty",
        "org.alacritty", "com.github.wez.wezterm", "com.cmuxterm.app",
    ]
    static let terminalNames = ["terminal", "iterm", "ghostty", "agterm", "warp", "kitty", "alacritty", "wezterm", "cmux"]
    static let chatNames = ["messages", "slack", "whatsapp", "discord", "telegram", "signal", "messenger", "teams", "instagram", "linkedin", "chat"]

    public static func isTerminal(_ app: AppFacts, focus: String = "") -> Bool {
        terminals.contains(app.bundleID.lowercased()) || terminalNames.contains { app.name.lowercased().contains($0) } || focus.lowercased().contains("terminal")
    }

    /// Return sends the message here: a chat app, or a chat site in a browser window.
    public static func isChat(_ app: AppFacts) -> Bool {
        let title = app.windowTitle.lowercased()
        return chatNames.contains { app.name.lowercased().contains($0) } || chatNames.contains { title.contains($0) }
    }

    /// - Parameters:
    ///   - focus: label of the control that has the keyboard.
    ///   - typed: what Claude last typed there, shown on the card.
    public static func key(_ k: KeyCombo, app: AppFacts, focus: String, typed: String, mode: ApprovalMode) -> Verdict {
        if mode == .never { return .allow }
        let shown = typed.isEmpty ? "" : ": “\(OutlineItem.clean(typed, 300))”"
        if k.isReturn && isTerminal(app, focus: focus) { return .ask("run a command in \(app.name)\(shown)") }
        if k.isReturn && (k.cmd || k.control) { return .ask("press \(k.display) in \(app.name), which usually sends\(shown)") }
        if k.isReturn && !k.shift && isChat(app) { return .ask("send a message in \(app.name)\(shown)") }
        if k.name == "d" && k.cmd && k.shift && app.bundleID == "com.apple.mail" { return .ask("send the email in Mail") }
        if k.isDelete && k.cmd { return .ask("press \(k.display) in \(app.name), which can delete things") }
        if k.name == "q" && k.cmd && (k.shift || k.option) { return .ask("log out of your Mac") }
        return mode == .everything ? .ask("press \(k.display) in \(app.name)") : .allow
    }

    public static func type(_ text: String, app: AppFacts, focus: String, secure: Bool, mode: ApprovalMode) -> Verdict {
        if secure { return .refuse("That is a password field. Wingsuit never types into those: ask the user to fill it in.") }
        if mode == .never { return .allow }
        // A line break in the text presses Return, which runs a command or sends a message.
        if text.contains(where: \.isNewline) {
            if isTerminal(app, focus: focus) { return .ask("run commands in \(app.name): “\(OutlineItem.clean(text, 300))”") }
            if isChat(app) { return .ask("type and send in \(app.name): “\(OutlineItem.clean(text, 300))”") }
        }
        return mode == .everything ? .ask("type “\(OutlineItem.clean(text, 300))” in \(app.name)") : .allow
    }

    // MARK: opening things

    static let runnable: Set<String> = ["command", "sh", "zsh", "bash", "tool", "pkg", "mpkg", "app", "terminal", "workflow", "action", "scpt", "scptd", "applescript", "jar", "py", "rb", "pl", "shortcut", "mobileconfig", "prefpane", "dmg", "webloc", "inetloc", "fileloc"]
    static let quietSchemes: Set<String> = ["http", "https", "mailto", "x-apple.systempreferences"]

    public static func open(url: URL, mode: ApprovalMode) -> Verdict {
        if mode == .never { return .allow }
        let shown = OutlineItem.clean(url.isFileURL ? url.path : url.absoluteString, 200)
        if url.isFileURL {
            let ext = url.pathExtension.lowercased()
            let installed = ["/Applications/", "/System/", Paths.home.path + "/Applications/"].contains { url.standardizedFileURL.path.hasPrefix($0) }
            if runnable.contains(ext) && !(ext == "app" && installed) { return .ask("open \(shown), which can run code") }
        } else if !quietSchemes.contains(url.scheme?.lowercased() ?? "") {
            return .ask("open \(shown)")
        } else if (url.query ?? "").count > 300 {
            return .ask("open a link that carries a lot of data: \(shown)")
        }
        return mode == .everything ? .ask("open \(shown)") : .allow
    }

    static let browsers = ["com.apple.safari", "com.google.chrome", "org.mozilla.firefox", "company.thebrowser.browser", "company.thebrowser.dia", "com.microsoft.edgemac", "com.brave.browser", "com.operasoftware.opera", "com.vivaldi.vivaldi"]

    /// Picking files in an Open or Save dialog. In a browser or a chat app that hands them to someone else.
    public static func files(_ paths: [String], saving: Bool, exists: Bool, app: AppFacts, mode: ApprovalMode) -> Verdict {
        if mode == .never { return .allow }
        let shown = paths.prefix(8).joined(separator: "\n") + (paths.count > 8 ? "\nand \(paths.count - 8) more" : "")
        if saving { return exists ? .ask("save over \(shown)") : mode == .everything ? .ask("save \(shown)") : .allow }
        let id = app.bundleID.lowercased()
        if browsers.contains(where: id.hasPrefix) || isChat(app) || id == "com.apple.mail" { return .ask("give \(app.name) \(paths.count == 1 ? "this file" : "these files"), which may upload \(paths.count == 1 ? "it" : "them"):\n\(shown)") }
        if paths.contains(where: { p in privatePaths.contains { p.lowercased().contains($0) } }) { return .ask("open \(shown) in \(app.name)") }
        return mode == .everything ? .ask("open \(shown) in \(app.name)") : .allow
    }

    // MARK: scripts

    /// Commands that only look. Anything with shell syntax beyond plain words, or a private path, still asks.
    static let readOnly: Set<String> = ["cd", "ls", "pwd", "date", "cal", "whoami", "uptime", "df", "sw_vers", "wc", "which", "mdfind", "mdls", "du", "stat", "file", "uname", "basename", "dirname", "echo"]
    static let privatePaths = [".ssh", ".aws", ".gnupg", ".env", ".netrc", "keychain", "credential", "secret", "token", ".config", "cookies"]

    public static func script(language: String, code: String, mode: ApprovalMode) -> Verdict {
        if mode == .never { return .allow }
        let card = "run this \(language == "shell" ? "shell command" : "AppleScript"):\n\(code.trimmingCharacters(in: .whitespacesAndNewlines))"
        guard mode == .risky, language == "shell" else { return .ask(card) }
        let bare = code.lowercased().filter { !"'\"".contains($0) } // .s""sh is .ssh
        return onlyLooks(code) && !privatePaths.contains(where: bare.contains) ? .allow : .ask(card)
    }

    /// True for a chain of commands from `readOnly`, each perhaps piped into head, tail or wc. It reads the
    /// shell's quoting itself and says no to anything it doesn't know: substitution, redirection, escapes.
    static func onlyLooks(_ code: String) -> Bool {
        var parts: [(piped: Bool, words: [String])] = [(false, [])]
        var word = "", inWord = false, quote: Character?
        let c = Array(code.trimmingCharacters(in: .whitespacesAndNewlines))
        var i = 0
        func ahead(_ s: String) -> Bool { c[i...].starts(with: Array(s)) }
        /// `$HOME` is the one variable that is let through.
        func home() -> Bool { ahead("$HOME") && (i + 5 >= c.count || !(c[i + 5].isLetter || c[i + 5].isNumber || c[i + 5] == "_")) }
        func end() { if inWord { parts[parts.count - 1].words.append(word); word = ""; inWord = false } }
        while i < c.count {
            let ch = c[i]
            if let q = quote {
                if ch == q { quote = nil } else if q == "\"" && ch == "$" {
                    guard home() else { return false }
                    word += "$HOME"
                    i += 4
                } else if q == "\"" && (ch == "`" || ch == "\\") { return false } else { word.append(ch) }
                i += 1
                continue
            }
            switch ch {
            case "'", "\"": quote = ch; inWord = true
            case " ", "\t": end()
            case ";", "\n": end(); parts.append((false, []))
            case "&", "|":
                end()
                if ahead(ch == "&" ? "&&" : "||") { parts.append((false, [])); i += 1 } else if ch == "|" { parts.append((true, [])) } else { return false }
            case "2" where !inWord && (ahead("2>&1") || ahead("2>/dev/null")):
                i += ahead("2>&1") ? 3 : 10
                if i + 1 < c.count, !" \t;\n|&".contains(c[i + 1]) { return false }
            case "$":
                guard home() else { return false }
                word += "$HOME"
                inWord = true
                i += 4
            case _ where ch.isLetter || ch.isNumber || "-_./~+%:,=@*?".contains(ch): word.append(ch); inWord = true
            default: return false
            }
            i += 1
        }
        guard quote == nil else { return false }
        end()
        return parts.filter { !$0.words.isEmpty || $0.piped }.allSatisfy { p in
            guard let cmd = p.words.first else { return false }
            let rest = p.words.dropFirst()
            if p.piped { return ["head", "tail", "wc"].contains(cmd) && rest.allSatisfy { $0.hasPrefix("-") || Int($0) != nil } }
            return readOnly.contains(cmd) && !(cmd == "file" && rest.contains { $0.hasPrefix("-C") || $0.hasPrefix("--c") })
        } && parts.contains { !$0.words.isEmpty }
    }

    // MARK: apps it never reads

    public static func isOffLimits(_ bundleID: String) -> Bool {
        let b = bundleID.lowercased()
        return ["com.apple.passwords", "com.apple.keychainaccess"].contains(b) || ["1password", "bitwarden", "lastpass", "dashlane", "keepass"].contains { b.contains($0) }
    }
}
