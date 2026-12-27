import AppKit
import ScreenCaptureKit
import SuitCore

/// A picture of one window, never the whole screen, sized so Claude's coordinates map straight back.
struct Shot {
    var jpeg: Data
    var pid: pid_t
    var origin: CGPoint // window's top-left on screen
    var scale: CGFloat // screen points per image pixel
    var size: CGSize // image pixels
    var glance: Glance?

    func screen(_ x: Double, _ y: Double) throws -> CGPoint {
        guard x >= 0, y >= 0, x <= size.width, y <= size.height else { throw SuitError("(\(Int(x)), \(Int(y))) is outside the \(Int(size.width))×\(Int(size.height)) screenshot") }
        return CGPoint(x: origin.x + x * scale, y: origin.y + y * scale)
    }
}

enum Shots {
    /// The window as a thumbnail, to notice changes. Costs no more than a look; nil when pictures are off.
    static func glance(pid: pid_t, frame: CGRect?) async -> Glance? {
        guard CGPreflightScreenCaptureAccess(), let w = try? await window(of: pid, near: frame) else { return nil }
        let c = SCStreamConfiguration()
        c.width = Glance.width * 4
        c.height = Glance.height * 4
        c.scalesToFit = false
        c.showsCursor = false
        c.ignoreShadowsSingleWindow = true
        guard let image = try? await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: w), configuration: c) else { return nil }
        return shrink(image)
    }

    private static func shrink(_ image: CGImage) -> Glance? {
        var gray = [UInt8](repeating: 0, count: Glance.width * Glance.height)
        let drawn = gray.withUnsafeMutableBytes { b -> Bool in
            guard let g = CGContext(data: b.baseAddress, width: Glance.width, height: Glance.height, bitsPerComponent: 8, bytesPerRow: Glance.width,
                                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            g.interpolationQuality = .medium
            g.draw(image, in: CGRect(x: 0, y: 0, width: Glance.width, height: Glance.height))
            return true
        }
        return drawn ? Glance(gray: gray) : nil
    }

    private static func window(of pid: pid_t, near frame: CGRect?) async throws -> SCWindow {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let mine = content.windows.filter { $0.owningApplication?.processID == pid && $0.windowLayer == 0 && $0.frame.width > 40 && $0.frame.height > 40 }
        func distance(_ w: SCWindow) -> CGFloat {
            guard let f = frame else { return -w.frame.width * w.frame.height }
            return abs(w.frame.minX - f.minX) + abs(w.frame.minY - f.minY) + abs(w.frame.width - f.width) + abs(w.frame.height - f.height)
        }
        guard let w = mine.min(by: { distance($0) < distance($1) }) else { throw SuitError("that app has no window on this screen") }
        return w
    }

    /// The app is only a thumbnail in Stage Manager's strip: a picture would be tiny and its x,y would mean nothing.
    static func parked(pid: pid_t, frame: CGRect?) async -> (state: Parked, shown: CGRect) {
        guard let f = frame, let w = try? await window(of: pid, near: f) else { return (.no, .zero) }
        return (Parked.state(shown: (w.frame.width, w.frame.height), real: (f.width, f.height)), w.frame)
    }

    static func capture(pid: pid_t, frame: CGRect?) async throws -> Shot {
        guard CGPreflightScreenCaptureAccess() else {
            CGRequestScreenCaptureAccess()
            throw SuitError("Screen Recording is off for Wingsuit, so there is no picture. Work from the text, or ask the user to turn it on in System Settings > Privacy & Security > Screen Recording.")
        }
        let w = try await window(of: pid, near: frame)
        let image = try await picture(of: w, fit: ShotSize.fit(width: w.frame.width, height: w.frame.height))
        guard let jpeg = jpeg(image, 0.72) else { throw SuitError("couldn't encode the screenshot") }
        return Shot(jpeg: jpeg, pid: pid, origin: w.frame.origin, scale: w.frame.width / CGFloat(image.width), size: CGSize(width: image.width, height: image.height), glance: shrink(image))
    }
    /// A small picture of the window for the user's phone: under 1 MB, and only if it can be taken without asking for anything.
    static func small(pid: pid_t, frame: CGRect) async throws -> Data? {
        guard CGPreflightScreenCaptureAccess(), await parked(pid: pid, frame: frame).state == .no else { return nil }
        let w = try await window(of: pid, near: frame)
        let image = try await picture(of: w, fit: ShotSize.fit(width: w.frame.width, height: w.frame.height, maxEdge: 1120))
        return [0.6, 0.35, 0.15].lazy.compactMap { jpeg(image, $0) }.first { $0.count < 1_000_000 }
    }

    private static func picture(of w: SCWindow, fit: (width: Int, height: Int)) async throws -> CGImage {
        let c = SCStreamConfiguration()
        c.width = fit.width
        c.height = fit.height
        c.showsCursor = false
        c.ignoreShadowsSingleWindow = true
        return try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: w), configuration: c)
    }

    private static func jpeg(_ image: CGImage, _ quality: Double) -> Data? {
        NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: quality])
    }
}
