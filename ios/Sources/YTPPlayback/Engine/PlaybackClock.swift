import Foundation
import YTPCore

/// The time labels under the seek bar (spec-ui 5.3): elapsed on the left; total length or time remaining on the right
/// (a tap toggles, persisted in `showRemainingKey`). Whole seconds, rounded down on both sides, so elapsed plus
/// remaining always adds up to the total ("1:47" + "-3:52" = "5:39").
public enum PlaybackClock {
    /// UserDefaults key of the right label's mode (true: time remaining).
    public static let showRemainingKey = "ytp.showRemaining"

    /// "0:00", "4:05", "1:02:03"; "–:––" while unknown.
    public static func elapsed(_ position: Double, duration: Double) -> String {
        guard position.isFinite else { return Format.time(nil as Double?) }
        let p = max(0, duration > 0 ? min(position, duration) : position)
        return Format.time(p)
    }

    /// "5:39"; "–:––" while unknown (0 or not finite).
    public static func total(_ duration: Double) -> String {
        Format.time(duration.isFinite && duration > 0 ? duration : nil)
    }

    /// Seconds left in whole seconds (total minus elapsed, both rounded down); nil while the length is unknown.
    public static func remainingSeconds(position: Double, duration: Double) -> Int? {
        guard duration.isFinite, duration > 0 else { return nil }
        let p = position.isFinite ? min(max(0, position), duration) : 0
        return max(0, Int(duration.rounded(.down)) - Int(p.rounded(.down)))
    }

    /// "-4:52", "-0:01", "-1:02:03", "-0:00" at the end; "–:––" while the length is unknown.
    public static func remaining(position: Double, duration: Double) -> String {
        guard let r = remainingSeconds(position: position, duration: duration) else { return Format.time(nil as Double?) }
        return "-" + Format.time(Double(r))
    }

    /// The right label in the chosen mode.
    public static func trailing(position: Double, duration: Double, showRemaining: Bool) -> String {
        showRemaining ? remaining(position: position, duration: duration) : total(duration)
    }

    /// VoiceOver value: "1:47 of 5:39" or "1:47, 3:52 remaining".
    public static func accessibilityValue(position: Double, duration: Double, showRemaining: Bool) -> String {
        let now = elapsed(position, duration: duration)
        guard duration.isFinite, duration > 0 else { return now }
        if showRemaining, let r = remainingSeconds(position: position, duration: duration) {
            return "\(now), \(Format.time(Double(r))) remaining"
        }
        return "\(now) of \(total(duration))"
    }
}
