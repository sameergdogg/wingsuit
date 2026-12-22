import Foundation

/// A tiny gray picture of a window, to tell whether it changed when its text can't: some apps draw everything
/// themselves and list only nameless buttons.
public struct Glance: Equatable, Sendable {
    public static let width = 96, height = 60
    let gray: [UInt8]

    public init?(gray: [UInt8]) {
        guard gray.count == Self.width * Self.height else { return nil }
        self.gray = gray
    }

    /// Whether it is a different picture, not just noise: a dialog, a new panel or a moved view is, a blinking cursor isn't.
    public func differs(from other: Glance) -> Bool {
        zip(gray, other.gray).count { abs(Int($0) - Int($1)) > 14 } > gray.count / 250
    }
}
