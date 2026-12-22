import AppKit
import SwiftUI

/// The little dot next to the pointer while Wingsuit listens or works and its bubble is closed.
@MainActor
final class OrbController: ObservableObject {
    enum Mood { case idle, listening, thinking, waiting, offline }

    @Published var mood: Mood = .idle { didSet { if mood != oldValue { refresh() } } }
    var enabled = UserDefaults.standard.object(forKey: "orb") as? Bool ?? true {
        didSet { UserDefaults.standard.set(enabled, forKey: "orb"); refresh() }
    }
    /// Who is working, shown next to the dot when it isn't the user's own request.
    @Published var caption: String?
    var suppressed = false { didSet { refresh() } } // while the bubble is open

    private let panel: NSPanel
    private var timer: Timer?

    init() {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 170, height: 26), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.contentView = NSHostingView(rootView: OrbView(controller: self))
        refresh()
    }

    func refresh() {
        let show = enabled && !suppressed && mood != .idle
        if show {
            if timer == nil {
                let t = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.follow() } }
                RunLoop.main.add(t, forMode: .common)
                timer = t
            }
            follow()
            panel.orderFrontRegardless()
        } else {
            timer?.invalidate()
            timer = nil
            panel.orderOut(nil)
        }
    }

    private func follow() {
        let m = NSEvent.mouseLocation
        panel.setFrameOrigin(NSPoint(x: m.x + 12, y: m.y - 34))
    }
}

struct OrbView: View {
    @ObservedObject var controller: OrbController

    var body: some View {
        let color: Color = switch controller.mood {
        case .idle: Theme.green
        case .listening: Theme.coral
        case .thinking: Theme.butter
        case .waiting: Theme.sky
        case .offline: Theme.lineSoft
        }
        ZStack {
            if controller.mood == .listening || controller.mood == .thinking {
                TimelineView(.animation) { ctx in
                    let phase = ctx.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 0.9) / 0.9
                    Circle().stroke(color, lineWidth: 2).scaleEffect(1 + phase * 0.9).opacity(0.9 * (1 - phase))
                }
            }
            Circle().fill(color).overlay(Circle().strokeBorder(Theme.ink, lineWidth: 2))
        }
        .frame(width: 12, height: 12)
        .frame(width: 26, height: 26)
        .overlay(alignment: .leading) {
            if let c = controller.caption {
                Text(c).font(.system(size: 11, weight: .bold, design: .rounded)).foregroundStyle(Theme.ink).lineLimit(1).fixedSize()
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Capsule().fill(Theme.paper)).overlay(Capsule().strokeBorder(Theme.ink, lineWidth: 1.5))
                    .offset(x: 26)
            }
        }
        .frame(width: 170, height: 26, alignment: .leading)
    }
}
