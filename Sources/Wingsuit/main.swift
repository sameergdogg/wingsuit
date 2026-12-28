import AppKit
import ServiceManagement
import SuitCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let suit = SuitController()
    private var statusItem: NSStatusItem!
    private let costLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let agentsItem = NSMenuItem(title: "Agents always allowed", action: nil, keyEquivalent: "")
    private let phoneItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let accessItem = NSMenuItem(title: "Turn on Accessibility…", action: #selector(access), keyEquivalent: "")

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "wind", accessibilityDescription: "Wingsuit")
        let menu = NSMenu()
        menu.delegate = self
        accessItem.target = self
        menu.addItem(accessItem)
        menu.addItem(item("Ask…  (tap ⌃Space, or hold it to talk)", #selector(ask)))
        menu.addItem(item("Stop  (Esc twice)", #selector(stop)))
        menu.addItem(item("New conversation", #selector(newChat)))
        menu.addItem(.separator())
        menu.addItem(submenu("Ask me before", [("Risky steps: send, delete, pay, scripts", ApprovalMode.risky.rawValue), ("Every step", ApprovalMode.everything.rawValue), ("Nothing (it can send and delete on its own)", ApprovalMode.never.rawValue)], #selector(pickApprovals(_:))))
        menu.addItem(submenu("Model", ClaudeSession.models, #selector(pickModel(_:))))
        agentsItem.submenu = NSMenu()
        menu.addItem(agentsItem)
        phoneItem.isEnabled = false
        menu.addItem(phoneItem)
        menu.addItem(item("Read answers aloud", #selector(toggleSpeak(_:))))
        menu.addItem(item("Open at login", #selector(toggleLogin(_:))))
        menu.addItem(item("Show task logs", #selector(showLogs)))
        menu.addItem(.separator())
        costLine.isEnabled = false
        menu.addItem(costLine)
        menu.addItem(item("Quit Wingsuit", #selector(quit), key: "q"))
        statusItem.menu = menu
        suit.start()
    }

    private func item(_ title: String, _ sel: Selector, key: String = "") -> NSMenuItem {
        let i = NSMenuItem(title: title, action: sel, keyEquivalent: key)
        i.target = self
        return i
    }

    private func submenu(_ title: String, _ choices: [(String, String)], _ sel: Selector) -> NSMenuItem {
        let m = NSMenu()
        for (t, id) in choices {
            let i = item(t, sel)
            i.representedObject = id
            m.addItem(i)
        }
        let top = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        top.submenu = m
        return top
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        accessItem.isHidden = suit.trusted
        let phone = suit.phone
        phoneItem.isHidden = !phone.setUp
        phoneItem.title = phone.trouble.map { "Not asking on your phone: \($0)" } ?? "Also asks on your phone"
        costLine.title = String(format: "This conversation: $%.4f at API prices", suit.claude.listCost)
        agentsItem.submenu?.removeAllItems()
        switch AgentTrust.setup() {
        case .asks: break
        case .trusted: agentsItem.submenu?.addItem(NSMenuItem(title: suit.approvals == .everything ? "An administrator trusts all agents, but “Every step” still asks" : "All agents work without asking (set by an administrator)", action: nil, keyEquivalent: ""))
        case .ignored(let why): agentsItem.submenu?.addItem(NSMenuItem(title: "agents.json is ignored: \(why)", action: nil, keyEquivalent: ""))
        }
        for (key, name) in suit.allowedAgents.sorted(by: { $0.value < $1.value }) {
            let i = item("\(name): stop allowing", #selector(forgetAgent(_:)))
            i.representedObject = key
            agentsItem.submenu?.addItem(i)
        }
        if suit.allowedAgents.isEmpty { agentsItem.submenu?.addItem(NSMenuItem(title: "None yet. Each one asks the first time.", action: nil, keyEquivalent: "")) }
        for i in menu.items {
            if i.action == #selector(toggleSpeak(_:)) { i.state = suit.speakReplies ? .on : .off }
            if i.action == #selector(toggleLogin(_:)) { i.state = SMAppService.mainApp.status == .enabled ? .on : .off }
            for s in i.submenu?.items ?? [] {
                let id = s.representedObject as? String
                s.state = id == suit.claude.model || id == suit.approvals.rawValue ? .on : .off
            }
        }
    }

    @objc private func showLogs() { NSWorkspace.shared.open(RunLog.dir) }
    @objc private func forgetAgent(_ sender: NSMenuItem) {
        if let k = sender.representedObject as? String { suit.disallow(k) }
    }

    @objc private func access() { suit.requestAccess() }
    @objc private func ask() { suit.summon() }
    @objc private func stop() { suit.stopEverything(note: "Stopped.") }
    @objc private func newChat() { suit.model.onNewChat?() }
    @objc private func toggleSpeak(_ sender: NSMenuItem) { suit.speakReplies.toggle() }

    @objc private func pickApprovals(_ sender: NSMenuItem) {
        if let m = (sender.representedObject as? String).flatMap(ApprovalMode.init) { suit.approvals = m }
    }

    @objc private func pickModel(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        UserDefaults.standard.set(id, forKey: "model")
        suit.claude.model = id
        suit.model.onNewChat?()
    }

    @objc private func toggleLogin(_ sender: NSMenuItem) {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() } else { try SMAppService.mainApp.register() }
        } catch { suit.model.note("Open at login: \(error.localizedDescription)") }
    }

    @objc private func quit() {
        suit.claude.stop()
        NSApp.terminate(nil)
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
