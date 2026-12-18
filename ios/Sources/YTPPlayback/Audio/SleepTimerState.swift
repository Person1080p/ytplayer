import Foundation
import YTPCore

/// Pure Foundation state machine for the sleep timer (compiles and tests on Linux and iOS).
public struct SleepTimerState: Equatable, Hashable, Sendable {
    public static let defaultFadeDuration: TimeInterval = 10.0

    public var mode: SleepTimerMode
    public var fadeDuration: TimeInterval

    public init(mode: SleepTimerMode = .off, fadeDuration: TimeInterval = SleepTimerState.defaultFadeDuration) {
        self.mode = mode
        self.fadeDuration = max(0, fadeDuration)
    }

    public var isActive: Bool { mode.isActive }

    /// Starts a countdown for `minutes` minutes from `now`. Non-positive values turn the timer off.
    public mutating func start(minutes: Int, now: Date = Date()) {
        guard minutes > 0 else {
            mode = .off
            return
        }
        mode = .countdown(endDate: now.addingTimeInterval(Double(minutes) * 60.0))
    }

    /// Extends an active countdown by `minutes`, or starts a fresh countdown if off / end-of-track.
    public mutating func extend(minutes: Int, now: Date = Date()) {
        guard minutes > 0 else { return }
        switch mode {
        case .countdown(let endDate):
            let base = max(endDate, now)
            mode = .countdown(endDate: base.addingTimeInterval(Double(minutes) * 60.0))
        case .off, .endOfTrack:
            start(minutes: minutes, now: now)
        }
    }

    public mutating func setEndOfTrack() {
        mode = .endOfTrack
    }

    public mutating func cancel() {
        mode = .off
    }

    /// Remaining seconds for `.countdown`, or `nil` when `.off` or `.endOfTrack`.
    public func remainingSeconds(now: Date = Date()) -> TimeInterval? {
        guard case .countdown(let endDate) = mode else { return nil }
        return max(0, endDate.timeIntervalSince(now))
    }

    /// Formatted remaining display string (`"15:00"`, `"1:05:30"`, `"End of track"`, or `nil` when off).
    public func formattedRemaining(now: Date = Date()) -> String? {
        switch mode {
        case .off:
            return nil
        case .endOfTrack:
            return "End of track"
        case .countdown(let endDate):
            let total = Int(ceil(max(0, endDate.timeIntervalSince(now))))
            let hours = total / 3600
            let minutes = (total % 3600) / 60
            let seconds = total % 60
            if hours > 0 {
                return String(format: "%d:%02d:%02d", hours, minutes, seconds)
            }
            return String(format: "%d:%02d", minutes, seconds)
        }
    }

    /// Returns true when a countdown has elapsed and playback should pause.
    public func shouldPauseOnTick(now: Date = Date()) -> Bool {
        guard case .countdown(let endDate) = mode else { return false }
        return now >= endDate
    }

    /// Returns true when the timer is armed to pause at the end of the current track.
    public func shouldPauseAtTrackEnd() -> Bool {
        mode == .endOfTrack
    }

    /// Smooth volume multiplier (`0.0...1.0`) implementing a smooth fade-out over the final `fadeDuration` seconds
    /// (default 10 s) using a raised-cosine curve (`0.5 * (1 - cos(pi * t))`).
    public func fadeVolume(now: Date = Date()) -> Float {
        guard case .countdown(let endDate) = mode else { return 1.0 }
        let remaining = endDate.timeIntervalSince(now)
        if remaining <= 0 { return 0.0 }
        guard fadeDuration > 0, remaining < fadeDuration else { return 1.0 }
        let t = remaining / fadeDuration
        let smooth = 0.5 * (1.0 - cos(Double.pi * t))
        return Float(min(1.0, max(0.0, smooth)))
    }

    /// If the countdown has expired at `now`, resets mode to `.off` and returns `true`.
    public mutating func consumeTickExpiration(now: Date = Date()) -> Bool {
        guard shouldPauseOnTick(now: now) else { return false }
        mode = .off
        return true
    }

    /// If armed for `.endOfTrack`, resets mode to `.off` and returns `true`.
    public mutating func consumeTrackEnd() -> Bool {
        guard shouldPauseAtTrackEnd() else { return false }
        mode = .off
        return true
    }
}
