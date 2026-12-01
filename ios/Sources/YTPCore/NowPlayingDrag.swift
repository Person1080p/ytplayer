import Foundation

/// Pure decision logic for the interactive Now Playing panel. Positions are the panel's vertical offset in points:
/// 0 = fully open, `height` (the full screen height) = off screen below, behind the mini player.
public enum NowPlayingDrag {
    /// Travel toward the other state (as a fraction of the screen) that toggles it on a slow release.
    public static let toggleFraction = 0.28
    /// A release faster than this (points/second) toward either state goes there regardless of distance.
    public static let flickVelocity = 800.0
    /// How far ahead the release velocity is projected when deciding (seconds of coasting).
    public static let projectionTime = 0.12
    /// Maximum rubber-band stretch when dragging up past fully open.
    public static let rubberLimit = 80.0

    /// Panel offset for a finger travel `translationY` (negative = up) from the open or closed resting position.
    /// Tracks the finger 1:1, clamps at the closed position and rubber-bands above fully open.
    public static func offset(startOpen: Bool, translationY: Double, height: Double) -> Double {
        let raw = (startOpen ? 0 : height) + translationY
        if raw >= 0 { return min(raw, max(0, height)) }
        return -rubberBand(-raw)
    }

    /// iOS-style rubber band: grows with `distance` but never exceeds `limit`.
    public static func rubberBand(_ distance: Double, limit: Double = rubberLimit) -> Double {
        guard distance > 0, limit > 0 else { return 0 }
        return (1 - 1 / (distance * 0.55 / limit + 1)) * limit
    }

    /// Open fraction (0...1) for a panel offset.
    public static func progress(offset: Double, height: Double) -> Double {
        guard height > 0 else { return offset <= 0 ? 1 : 0 }
        return min(1, max(0, 1 - offset / height))
    }

    /// Whether the first movement is a vertical drag (vs a horizontal swipe).
    public static func isVertical(dx: Double, dy: Double) -> Bool { abs(dy) > abs(dx) * 1.2 }

    /// Release decision: whether the panel ends open. `translationY` / `velocityY` are the finger travel and speed
    /// (points, points/second, negative = up). A flick wins outright; otherwise the travel projected a little
    /// ahead by the velocity must pass `toggleFraction` of the screen.
    public static func shouldOpen(startOpen: Bool, translationY: Double, velocityY: Double, height: Double) -> Bool {
        guard height > 0 else { return startOpen }
        // Travel and speed toward the other state: down when starting open, up when starting closed.
        let travel = startOpen ? translationY : -translationY
        let speed = startOpen ? velocityY : -velocityY
        let toggles: Bool
        if speed >= flickVelocity {
            toggles = true
        } else if speed <= -flickVelocity {
            toggles = false
        } else {
            toggles = travel + speed * projectionTime > toggleFraction * height
        }
        return toggles != startOpen
    }

    /// Initial velocity for a SwiftUI spring that animates from `from` to `to`, continuing the gesture's
    /// `velocity` (points/second). SwiftUI expresses it relative to the animated distance per second.
    public static func springVelocity(from: Double, to: Double, velocity: Double) -> Double {
        let distance = to - from
        guard abs(distance) >= 1 else { return 0 }
        return min(20, max(-20, velocity / distance))
    }
}
