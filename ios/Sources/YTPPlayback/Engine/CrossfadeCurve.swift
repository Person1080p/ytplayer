import Foundation

/// Equal-power crossfade (web `startFade`, spec-playback 1.4): every 50 ms `new = vol·sin(t·π/2)`,
/// `old = vol·cos(t·π/2)`; the clock starts once the new player is actually playing.
public enum CrossfadeCurve {
    public static let stepInterval: TimeInterval = 0.05

    /// (incoming, outgoing) gains for progress `t` in 0...1.
    public static func gains(progress t: Double, volume: Double = 1) -> (incoming: Double, outgoing: Double) {
        let p = min(max(t, 0), 1)
        return (volume * sin(p * .pi / 2), volume * cos(p * .pi / 2))
    }

    /// Progress of a fade of `seconds` that started at `start` (nil: the new player isn't playing yet → 0).
    public static func progress(start: Date?, now: Date, seconds: Double) -> Double {
        guard let start, seconds > 0 else { return start == nil ? 0 : 1 }
        return min(1, max(0, now.timeIntervalSince(start) / seconds))
    }
}
