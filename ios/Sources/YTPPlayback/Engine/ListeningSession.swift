import Foundation
import YTPCore

/// One play of one track (web `beginSession` / `report`, spec-playback 1.7): a random 16-char base36 id, the
/// time of the last report (nil until the "start" report was sent), progress every 15 s.
public struct ListeningSession: Hashable, Sendable {
    public static let progressInterval: TimeInterval = 15

    public let id: String
    public let track: Track
    public private(set) var lastReportAt: Date?

    public init(id: String, track: Track) {
        self.id = id
        self.track = track
    }

    public var started: Bool { lastReportAt != nil }

    /// The "start" event, once (on the first `playing`).
    public mutating func start(now: Date, position: Double, duration: Double?, source: AudioSource?) -> PlaybackEvent? {
        guard lastReportAt == nil else { return nil }
        lastReportAt = now
        return event(.start, position: position, duration: duration, source: source)
    }

    /// A "progress" event when more than 15 s passed since the last report.
    public mutating func progress(now: Date, position: Double, duration: Double?, source: AudioSource?) -> PlaybackEvent? {
        guard let last = lastReportAt, now.timeIntervalSince(last) >= Self.progressInterval else { return nil }
        lastReportAt = now
        return event(.progress, position: position, duration: duration, source: source)
    }

    public func end(position: Double, duration: Double?, source: AudioSource?) -> PlaybackEvent {
        event(.end, position: position, duration: duration, source: source)
    }

    func event(_ kind: PlaybackEvent.Kind, position: Double, duration: Double?, source: AudioSource?) -> PlaybackEvent {
        let d = duration.flatMap { $0 > 0 && $0.isFinite ? $0 : nil } ?? track.duration.map(Double.init)
        return PlaybackEvent(sessionId: id, track: track, event: kind, position: max(0, position), duration: d, source: source)
    }
}
