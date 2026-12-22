import AppKit
import SuitCore
import QuartzCore
import SwiftUI

/// The coral ring + caption: around a control Claude is about to use, or one it's showing the user.
/// Click-through, above everything, and it follows the control as its window moves or scrolls.
@MainActor
final class PointerOverlay {
    struct Target {
        /// Where the control is now, or nil when it's gone. Called about three times a second.
        var frame: () async -> CGRect?
        var caption: String
        var step: String?
    }

    private(set) var target: Target?
    private(set) var screenRect: CGRect?

    private var window: NSWindow?
    private var ringView: RingView?
    private var caption: NSHostingView<CaptionView>?
    private var tracker: Task<Void, Never>?

    /// Shows the ring until `hide`, or for `flash` seconds. False when the control has no place on screen.
    @discardableResult
    func show(_ t: Target, flash: Double? = nil) async -> Bool {
        guard let r = await t.frame(), r.width > 0 else { return false }
        tracker?.cancel()
        target = t
        place(r)
        window?.alphaValue = 1
        tracker = Task { [weak self] in
            if let flash {
                try? await Task.sleep(for: .seconds(flash))
                if !Task.isCancelled { self?.hide() }
                return
            }
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(350))
                guard let self, let t = self.target, !Task.isCancelled else { return }
                let now = await t.frame()
                guard !Task.isCancelled else { return }
                if let now, now.width > 0 {
                    if now != self.screenRect { self.place(now) }
                    self.window?.alphaValue = 1
                } else {
                    self.window?.alphaValue = 0 // scrolled away or closed
                }
            }
        }
        return true
    }

    func hide() {
        tracker?.cancel()
        tracker = nil
        target = nil
        screenRect = nil
        window?.orderOut(nil)
    }

    private func place(_ targetCG: CGRect) {
        guard let t = target else { return }
        screenRect = targetCG
        let pad: CGFloat = 7
        let ring = targetCG.insetBy(dx: -pad, dy: -pad)
        let win = ensureWindow()
        let cap = captionView(for: t)
        let capSize = cap.fittingSize
        let screen = Screens.screen(containingCG: CGPoint(x: ring.midX, y: ring.midY))
        let vis = screen.map { Screens.cgRect($0.visibleFrame) } ?? ring.insetBy(dx: -400, dy: -400)

        // Caption below the ring if it fits, else above; centered on it, kept on screen.
        var capOrigin = CGPoint(x: ring.midX - capSize.width / 2, y: ring.maxY + 12)
        if capOrigin.y + capSize.height > vis.maxY - 8 { capOrigin.y = ring.minY - 12 - capSize.height }
        capOrigin.x = min(max(vis.minX + 8, capOrigin.x), vis.maxX - capSize.width - 8)
        let capRect = CGRect(origin: capOrigin, size: capSize)

        let margin: CGFloat = 24 // room for the pulse and the hard shadow
        let frameCG = ring.union(capRect).insetBy(dx: -margin, dy: -margin)
        win.setFrame(Screens.appKitRect(frameCG), display: false)
        // Subviews use a flipped (top-left) coordinate space relative to frameCG.
        let local = { (r: CGRect) in CGRect(x: r.minX - frameCG.minX, y: r.minY - frameCG.minY, width: r.width, height: r.height) }
        ringView?.frame = CGRect(origin: .zero, size: frameCG.size)
        ringView?.ringRect = local(ring)
        cap.frame = local(capRect)
        win.orderFrontRegardless()
    }

    private func captionView(for t: Target) -> NSHostingView<CaptionView> {
        let v = CaptionView(caption: t.caption, step: t.step)
        if let c = caption { c.rootView = v; c.invalidateIntrinsicContentSize(); return c }
        let c = NSHostingView(rootView: v)
        caption = c
        window?.contentView?.addSubview(c)
        return c
    }

    private func ensureWindow() -> NSWindow {
        if let w = window { return w }
        let w = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false
        w.ignoresMouseEvents = true
        w.level = .statusBar
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        w.isReleasedWhenClosed = false
        let root = FlippedView()
        w.contentView = root
        let ring = RingView()
        root.addSubview(ring)
        ringView = ring
        window = w
        return w
    }
}

final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// Ink outline + coral ring + a coral pulse growing out of it.
final class RingView: NSView {
    private let outline = CAShapeLayer()
    private let ring = CAShapeLayer()
    private let pulse = CAShapeLayer()

    var ringRect: CGRect = .zero { didSet { layoutRing() } }

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        for l in [pulse, outline, ring] {
            l.fillColor = nil
            layer?.addSublayer(l)
        }
        outline.strokeColor = Theme.nsInk.cgColor
        outline.lineWidth = 7
        ring.strokeColor = Theme.nsCoral.cgColor
        ring.lineWidth = 3.5
        pulse.strokeColor = Theme.nsCoral.cgColor
        pulse.lineWidth = 3
    }

    required init?(coder: NSCoder) { fatalError() }

    private func layoutRing() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let local = CGRect(origin: .zero, size: ringRect.size)
        let radius = min(10, min(ringRect.width, ringRect.height) / 2)
        let path = CGPath(roundedRect: local, cornerWidth: radius, cornerHeight: radius, transform: nil)
        for l in [outline, ring, pulse] {
            l.bounds = local
            l.position = CGPoint(x: ringRect.midX, y: ringRect.midY)
            l.path = path
        }
        CATransaction.commit()
        if pulse.animation(forKey: "pulse") == nil {
            let grow = CABasicAnimation(keyPath: "transform.scale")
            grow.fromValue = 1.0
            grow.toValue = 1.0 + min(0.6, 24 / max(ringRect.width, ringRect.height, 1))
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.9
            fade.toValue = 0.0
            let g = CAAnimationGroup()
            g.animations = [grow, fade]
            g.duration = 1.1
            g.repeatCount = .infinity
            g.timingFunction = CAMediaTimingFunction(name: .easeOut)
            pulse.add(g, forKey: "pulse")
        }
    }
}

struct CaptionView: View {
    var caption: String
    var step: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if let step, !step.isEmpty {
                Text(step.uppercased())
                    .font(.system(size: 10, weight: .heavy, design: .rounded))
                    .foregroundStyle(Theme.ink)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Capsule().fill(Theme.green))
                    .overlay(Capsule().strokeBorder(Theme.ink, lineWidth: 1.5))
            }
            Text(caption)
                .font(.system(size: 13, weight: .semibold, design: .rounded))
                .foregroundStyle(Theme.ink)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .frame(maxWidth: 320, alignment: .leading)
        .fixedSize()
        .card(radius: 10, fill: Theme.butter, shadow: 3)
        .padding(.trailing, 4).padding(.bottom, 4)
    }
}
