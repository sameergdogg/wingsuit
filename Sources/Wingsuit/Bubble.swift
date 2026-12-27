import AppKit
import Combine
import SuitCore
import SwiftUI

/// A yes-or-no the user is being asked. `remember` adds an Always button.
struct Approval: Equatable {
    var who: String
    var what: String
    var remember = false
}

@MainActor
final class ChatModel: ObservableObject {
    struct Message: Identifiable, Equatable {
        enum Role { case user, assistant, note }
        let id = UUID()
        var role: Role
        var text: String
    }

    enum Status: Equatable {
        case idle
        case listening
        case working(String)
        case waiting
        case problem(String)
    }

    @Published var messages: [Message] = []
    @Published var input = ""
    @Published var status: Status = .idle
    @Published var headline: String?
    /// The risky step waiting for a yes, completing "Claude wants to …".
    @Published var approval: Approval?
    @Published var action: (title: String, run: () -> Void)?
    @Published var focusToken = 0
    @Published var contentHeight: CGFloat = 0

    var onSend: ((String) -> Void)?
    var onNext: (() -> Void)?
    var onStop: (() -> Void)?
    var onNewChat: (() -> Void)?
    var onClose: (() -> Void)?
    var onMic: (() -> Void)?
    var onApproval: ((Answer) -> Void)?

    var isBusy: Bool {
        if case .working = status { return true }
        return status == .waiting
    }

    func appendAssistant(_ delta: String) {
        if let last = messages.last, last.role == .assistant {
            messages[messages.count - 1].text += delta
        } else {
            messages.append(Message(role: .assistant, text: delta))
        }
    }

    /// A new assistant message (after tool calls) starts a new paragraph, not a new bubble row.
    func assistantParagraphBreak() {
        if let last = messages.last, last.role == .assistant, !last.text.hasSuffix("\n\n"), !last.text.isEmpty {
            messages[messages.count - 1].text += "\n\n"
        }
    }

    func note(_ text: String) { messages.append(Message(role: .note, text: text)) }

    static func == (a: ChatModel, b: ChatModel) -> Bool { a === b }
}

struct BubbleView: View {
    @ObservedObject var model: ChatModel
    @FocusState private var inputFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if let h = model.headline {
                Text(h)
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .foregroundStyle(Theme.ink)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Capsule().fill(Theme.mint))
                    .overlay(Capsule().strokeBorder(Theme.ink, lineWidth: 1.5))
            }
            if !model.messages.isEmpty { transcript }
            if let a = model.approval { approvalCard(a) }
            if model.status == .waiting { waitingBar }
            if let a = model.action {
                Button(a.title) { a.run() }.buttonStyle(InkButton(fill: Theme.green))
            }
            inputRow
        }
        .padding(12)
        .frame(width: 360, alignment: .leading)
        .card()
        .padding(.trailing, 5).padding(.bottom, 5)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { model.contentHeight = $0 }
        .onChange(of: model.focusToken) { inputFocused = true }
        .onExitCommand { model.onClose?() }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Circle().fill(statusColor).frame(width: 10, height: 10).overlay(Circle().strokeBorder(Theme.ink, lineWidth: 1.5))
            Text(statusText).font(.system(size: 12, weight: .semibold, design: .rounded)).foregroundStyle(Theme.ink2).lineLimit(1)
            Spacer()
            if model.isBusy {
                Button { model.onStop?() } label: { Image(systemName: "stop.fill") }.buttonStyle(IconButton()).help("Stop (Esc twice, anywhere)")
            }
            Button { model.onNewChat?() } label: { Image(systemName: "arrow.counterclockwise") }.buttonStyle(IconButton()).help("New conversation")
            Button { model.onClose?() } label: { Image(systemName: "xmark") }.buttonStyle(IconButton()).help("Close and stop (Esc)")
        }
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(model.messages) { m in row(m).id(m.id) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 320)
            .fixedSize(horizontal: false, vertical: true)
            .onChange(of: model.messages) {
                if let last = model.messages.last { proxy.scrollTo(last.id, anchor: .bottom) }
            }
        }
    }

    @ViewBuilder
    private func row(_ m: ChatModel.Message) -> some View {
        switch m.role {
        case .user:
            Text(m.text)
                .font(.system(size: 12, design: .rounded))
                .foregroundStyle(Theme.ink2)
                .padding(.horizontal, 8).padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 8).fill(Theme.ground))
                .frame(maxWidth: .infinity, alignment: .trailing)
        case .assistant:
            Text(markdown(m.text))
                .font(.system(size: 13.5, design: .rounded))
                .foregroundStyle(Theme.ink)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        case .note:
            Text(m.text)
                .font(.system(size: 11.5, design: .rounded))
                .foregroundStyle(Theme.ink3)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func approvalCard(_ a: Approval) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("\(a.who) wants to", systemImage: "hand.raised.fill")
                .font(.system(size: 12, weight: .bold, design: .rounded)).foregroundStyle(Theme.coralDeep)
            ScrollView {
                Text(a.what)
                    .font(.system(size: 12.5, weight: .semibold, design: a.what.contains("\n") ? .monospaced : .rounded))
                    .foregroundStyle(Theme.ink)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 180)
            .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button(Answer.no.button(remember: a.remember)) { model.onApproval?(.no) }.buttonStyle(InkButton(fill: Theme.paper))
                Spacer()
                if a.remember { Button(Answer.always.button(remember: true)) { model.onApproval?(.always) }.buttonStyle(InkButton(fill: Theme.paper)) }
                Button(Answer.yes.button(remember: a.remember)) { model.onApproval?(.yes) }.buttonStyle(InkButton(fill: Theme.green))
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.butter.opacity(0.5)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.ink, lineWidth: 1.5))
    }

    private var waitingBar: some View {
        HStack {
            Image(systemName: "hand.point.up.left.fill").foregroundStyle(Theme.coralDeep)
            Text("Your turn: do the highlighted step").font(.system(size: 12, weight: .semibold, design: .rounded)).foregroundStyle(Theme.ink)
            Spacer()
            Button("Next ▸") { model.onNext?() }.buttonStyle(InkButton(fill: Theme.butter))
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.blushOrSky))
    }

    private var inputRow: some View {
        HStack(spacing: 8) {
            TextField(model.status == .listening ? "Listening…" : "What should I do?", text: $model.input)
                .textFieldStyle(.plain)
                .font(.system(size: 13, design: .rounded))
                .padding(.horizontal, 10).padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 9).fill(Theme.ground))
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Theme.ink, lineWidth: 1.5))
                .focused($inputFocused)
                .onSubmit(send)
            Button { model.onMic?() } label: {
                Image(systemName: model.status == .listening ? "mic.fill" : "mic")
            }
            .buttonStyle(IconButton(fill: model.status == .listening ? Theme.coral : Theme.paper))
            .help("Hold ⌃Space anywhere to talk, or click to start / stop")
        }
    }

    private func send() {
        let t = model.input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        model.input = ""
        model.onSend?(t)
    }

    private var statusText: String {
        switch model.status {
        case .idle: return "Wingsuit"
        case .listening: return "Listening… let go of ⌃Space to send"
        case .working(let s): return s
        case .waiting: return "Waiting for you"
        case .problem(let s): return s
        }
    }

    private var statusColor: Color {
        switch model.status {
        case .idle: return Theme.green
        case .listening: return Theme.coral
        case .working: return Theme.butter
        case .waiting: return Theme.sky
        case .problem: return Theme.coralDeep
        }
    }

    /// Inline markdown, with `code` spans drawn as keycaps (shortcuts are what Claude puts in code).
    private func markdown(_ s: String) -> AttributedString {
        guard var a = try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) else {
            return AttributedString(s)
        }
        for run in a.runs where run.inlinePresentationIntent?.contains(.code) == true {
            a[run.range].font = .system(size: 12, weight: .bold, design: .rounded)
            a[run.range].backgroundColor = Theme.butter
            a[run.range].foregroundColor = Theme.ink
        }
        return a
    }
}

extension Theme {
    static let blushOrSky = Color(hex: 0xEAF4FF)
}

struct IconButton: ButtonStyle {
    var fill: Color = Theme.paper
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11, weight: .bold))
            .foregroundStyle(Theme.ink)
            .frame(width: 24, height: 24)
            .background(RoundedRectangle(cornerRadius: 7).fill(configuration.isPressed ? Theme.lineSoft : fill))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Theme.ink, lineWidth: 1.5))
            .contentShape(Rectangle())
    }
}

struct InkButton: ButtonStyle {
    var fill: Color
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .bold, design: .rounded))
            .foregroundStyle(Theme.ink)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 8).fill(fill))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.ink, lineWidth: 1.5))
            .background(RoundedRectangle(cornerRadius: 8).fill(Theme.ink).offset(x: configuration.isPressed ? 0 : 2, y: configuration.isPressed ? 0 : 2))
            .offset(x: configuration.isPressed ? 2 : 0, y: configuration.isPressed ? 2 : 0)
    }
}

/// The panel that hosts the bubble. Non-activating: the app you were in stays active, but the panel
/// can still take keyboard focus for the text field.
final class BubblePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class BubbleController {
    let model: ChatModel
    let panel: BubblePanel
    private let hosting: NSHostingView<BubbleView>
    private var anchorTopLeft = CGPoint.zero // CG coords
    private var cancellables = Set<AnyCancellable>()

    var isVisible: Bool { panel.isVisible }

    init(model: ChatModel) {
        self.model = model
        panel = BubblePanel(contentRect: NSRect(x: 0, y: 0, width: 370, height: 120), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        hosting = NSHostingView(rootView: BubbleView(model: model))
        hosting.sizingOptions = []
        panel.contentView = hosting
        model.$contentHeight.removeDuplicates().sink { [weak self] h in self?.resize(height: h) }.store(in: &cancellables)
        NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: panel, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let f = Screens.cgRect(self.panel.frame)
                self.anchorTopLeft = CGPoint(x: f.minX, y: f.minY)
            }
        }
    }

    /// Opens next to the pointer (`cursor` in CG coords), below-right of it, kept on screen.
    func show(near cursor: CGPoint, focus: Bool) {
        let screen = Screens.screen(containingCG: cursor)
        let vis = screen.map { Screens.cgRect($0.visibleFrame) } ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let w: CGFloat = 370
        let h = max(model.contentHeight, 120)
        var x = cursor.x + 22, y = cursor.y + 18
        if x + w > vis.maxX - 8 { x = cursor.x - 22 - w }
        if y + h > vis.maxY - 8 { y = max(vis.minY + 8, cursor.y - 18 - h) }
        anchorTopLeft = CGPoint(x: max(vis.minX + 8, x), y: y)
        resize(height: h)
        if focus {
            panel.makeKeyAndOrderFront(nil)
            model.focusToken += 1
        } else {
            panel.orderFrontRegardless()
        }
    }

    func focusInput() {
        panel.makeKeyAndOrderFront(nil)
        model.focusToken += 1
    }

    func hide() { panel.orderOut(nil) }

    /// Hands the keyboard back to the app underneath, so typed keys land there and not in the bubble.
    func releaseKeyboard() {
        guard panel.isKeyWindow else { return }
        panel.makeFirstResponder(nil)
        panel.resignKey()
        panel.orderFrontRegardless()
    }

    /// Whether a screen point (CG coords) is on the bubble.
    func covers(_ p: CGPoint) -> Bool { panel.isVisible && Screens.cgRect(panel.frame).insetBy(dx: -4, dy: -4).contains(p) }

    /// Moves the bubble so it doesn't cover `avoid` (CG coords), e.g. the widget being pointed at.
    func moveOutOfTheWay(of avoid: CGRect) {
        guard panel.isVisible else { return }
        let f = Screens.cgRect(panel.frame)
        let keepOut = avoid.insetBy(dx: -16, dy: -16)
        guard f.intersects(keepOut) else { return }
        let vis = Screens.screen(containingCG: CGPoint(x: avoid.midX, y: avoid.midY)).map { Screens.cgRect($0.visibleFrame) } ?? f
        let candidates = [
            CGPoint(x: keepOut.maxX + 8, y: min(max(vis.minY + 8, keepOut.minY), vis.maxY - f.height - 8)),
            CGPoint(x: keepOut.minX - f.width - 8, y: min(max(vis.minY + 8, keepOut.minY), vis.maxY - f.height - 8)),
            CGPoint(x: min(max(vis.minX + 8, keepOut.minX), vis.maxX - f.width - 8), y: keepOut.maxY + 8),
            CGPoint(x: min(max(vis.minX + 8, keepOut.minX), vis.maxX - f.width - 8), y: keepOut.minY - f.height - 8),
        ]
        for c in candidates {
            let r = CGRect(origin: c, size: f.size)
            if vis.contains(r) && !r.intersects(keepOut) {
                anchorTopLeft = c
                resize(height: f.height)
                return
            }
        }
    }

    private func resize(height: CGFloat) {
        let h = max(60, height)
        let w: CGFloat = 370
        var top = anchorTopLeft
        if let vis = Screens.screen(containingCG: top).map({ Screens.cgRect($0.visibleFrame) }), top.y + h > vis.maxY - 8 {
            top.y = max(vis.minY + 8, vis.maxY - 8 - h)
        }
        panel.setFrame(Screens.appKitRect(CGRect(x: top.x, y: top.y, width: w, height: h)), display: true)
    }
}
