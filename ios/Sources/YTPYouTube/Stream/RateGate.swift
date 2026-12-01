import Foundation
import YTPCore

/// Global pause of YouTube resolves after consecutive blocks: 30 s, 2 min, 10 min (spec-playback 3.2.2).
public actor RateGate {
    static let pauses: [Double] = [30, 120, 600]
    let clock: any Clock
    private var strikes = 0
    private var until: Date?

    public init(clock: any Clock) { self.clock = clock }

    /// Throws `.rateLimited` while paused.
    public func check() throws {
        if let u = until, u > clock.now() { throw YTPError.rateLimited(PlayabilityClassifier.rateLimitedMessage) }
    }

    public func tripped() {
        let secs = Self.pauses[min(strikes, Self.pauses.count - 1)]
        strikes += 1
        until = clock.now().addingTimeInterval(secs)
    }

    public func succeeded() {
        strikes = 0
        until = nil
    }

    public var pausedUntil: Date? { until.flatMap { $0 > clock.now() ? $0 : nil } }
}
