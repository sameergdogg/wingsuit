import Foundation

/// When a `wait` step has waited long enough.
///
/// Claude adds a short wait after most clicks although every step already settles by itself, and those waits were a
/// quarter of all the time jobs took. So a short one ends as soon as the screen is still, and only a long one, or
/// one that names what it is waiting for, really waits.
public struct Patience: Sendable {
    public let most: Double
    let until: String?, gone: String?

    public init(seconds: Double?, until: String? = nil, gone: String? = nil) {
        let named = until != nil || gone != nil
        most = min(named ? 300 : 30, // the helper stops listening at 330
                    max(0.1, seconds ?? (named ? 120 : 5)))
        self.until = until?.lowercased()
        self.gone = gone?.lowercased()
    }

    /// - Parameters:
    ///   - waited: seconds since the wait began
    ///   - changed: whether the screen differs from what Claude last saw
    ///   - still: seconds since the screen last changed
    public func over(waited: Double, changed: Bool, still: Double, screen: [OutlineItem]) -> Bool {
        if waited >= most { return true }
        if until != nil || gone != nil { return met(screen) }
        if most <= 3 { return still >= 0.3 && (changed || waited >= 0.9) }
        return changed && still >= 0.6
    }

    /// Whether what it was waiting for has happened; true when nothing was named.
    public func met(_ screen: [OutlineItem]) -> Bool {
        let shows = { (t: String) in screen.contains { $0.label.lowercased().contains(t) || ($0.value ?? "").lowercased().contains(t) } }
        if let until { return shows(until) }
        if let gone { return !screen.isEmpty && !shows(gone) } // an unreadable window proves nothing
        return true
    }
}
