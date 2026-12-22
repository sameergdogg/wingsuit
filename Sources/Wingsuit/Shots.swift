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

    func screen(_ x: Double, _ y: Double) throws -> CGPoint {
        guard x >= 0, y >= 0, x <= size.width, y <= size.height else { throw SuitError("(\(Int(x)), \(Int(y))) is outside the \(Int(size.width))×\(Int(size.height)) screenshot") }
        return CGPoint(x: origin.x + x * scale, y: origin.y + y * scale)
    }
}

enum Shots {
    static func capture(pid: pid_t, frame: CGRect?) async throws -> Shot {
        guard CGPreflightScreenCaptureAccess() else {
            CGRequestScreenCaptureAccess()
            throw SuitError("Screen Recording is off for Wingsuit, so there is no picture. Work from the text, or ask the user to turn it on in System Settings > Privacy & Security > Screen Recording.")
        }
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let mine = content.windows.filter { $0.owningApplication?.processID == pid && $0.windowLayer == 0 && $0.frame.width > 40 && $0.frame.height > 40 }
        func distance(_ w: SCWindow) -> CGFloat {
            guard let f = frame else { return -w.frame.width * w.frame.height }
            return abs(w.frame.minX - f.minX) + abs(w.frame.minY - f.minY) + abs(w.frame.width - f.width) + abs(w.frame.height - f.height)
        }
        guard let w = mine.min(by: { distance($0) < distance($1) }) else { throw SuitError("that app has no window on this screen") }
        let fit = ShotSize.fit(width: w.frame.width, height: w.frame.height)
        let c = SCStreamConfiguration()
        c.width = fit.width
        c.height = fit.height
        c.showsCursor = false
        c.ignoreShadowsSingleWindow = true
        let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: w), configuration: c)
        guard let jpeg = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.72]) else { throw SuitError("couldn't encode the screenshot") }
        return Shot(jpeg: jpeg, pid: pid, origin: w.frame.origin, scale: w.frame.width / CGFloat(image.width), size: CGSize(width: image.width, height: image.height))
    }
}
