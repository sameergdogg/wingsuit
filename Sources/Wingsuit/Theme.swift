import AppKit
import SwiftUI

/// sameer.world colors, light. Kept to ink outlines, paper cards, hard shadows, green when ready,
/// coral as the one loud thing (the pointer ring).
enum Theme {
    static let ink = Color(hex: 0x0C1116)
    static let ink2 = Color(hex: 0x3A4650)
    static let ink3 = Color(hex: 0x6B7681)
    static let paper = Color.white
    static let ground = Color(hex: 0xF4F7FA)
    static let lineSoft = Color(hex: 0xD6DEE6)
    static let green = Color(hex: 0x17D65A)
    static let greenDeep = Color(hex: 0x0E9E43)
    static let mint = Color(hex: 0xD9F8E4)
    static let coral = Color(hex: 0xFF4F45)
    static let coralDeep = Color(hex: 0xD93A31)
    static let butter = Color(hex: 0xFFE99A)
    static let sky = Color(hex: 0xC9E4FF)

    static let nsInk = NSColor(hex: 0x0C1116)
    static let nsCoral = NSColor(hex: 0xFF4F45)
    static let nsGreen = NSColor(hex: 0x17D65A)
}

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

extension NSColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }
}

/// The card look: paper fill, 2px ink outline, hard ink shadow offset down-right.
struct Card: ViewModifier {
    var radius: CGFloat = 14
    var fill: Color = Theme.paper
    var shadow: CGFloat = 4

    func body(content: Content) -> some View {
        content
            .background(RoundedRectangle(cornerRadius: radius).fill(fill))
            .overlay(RoundedRectangle(cornerRadius: radius).strokeBorder(Theme.ink, lineWidth: 2))
            .background(RoundedRectangle(cornerRadius: radius).fill(Theme.ink).offset(x: shadow, y: shadow))
    }
}

extension View {
    func card(radius: CGFloat = 14, fill: Color = Theme.paper, shadow: CGFloat = 4) -> some View {
        modifier(Card(radius: radius, fill: fill, shadow: shadow))
    }
}

/// Global coordinates: CoreGraphics (top-left of the primary display, y down) vs AppKit
/// (bottom-left of the primary display, y up). Accessibility and CGEvent use the first.
enum Screens {
    static var locked: Bool { (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false }

    static var primaryHeight: CGFloat { NSScreen.screens.first?.frame.height ?? 0 }

    static func appKitRect(_ cg: CGRect) -> NSRect {
        NSRect(x: cg.minX, y: primaryHeight - cg.maxY, width: cg.width, height: cg.height)
    }

    static func cgRect(_ ns: NSRect) -> CGRect {
        CGRect(x: ns.minX, y: primaryHeight - ns.maxY, width: ns.width, height: ns.height)
    }

    static func cgPoint(_ ns: NSPoint) -> CGPoint { CGPoint(x: ns.x, y: primaryHeight - ns.y) }

    static var mouseCG: CGPoint { cgPoint(NSEvent.mouseLocation) }

    static func screen(containingCG p: CGPoint) -> NSScreen? {
        let ns = NSPoint(x: p.x, y: primaryHeight - p.y)
        return NSScreen.screens.first { NSMouseInRect(ns, $0.frame, false) } ?? NSScreen.main
    }
}
