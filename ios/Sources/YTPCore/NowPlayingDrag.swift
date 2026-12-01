import Foundation

/// Pure decision logic for the interactive Now Playing drag (open fraction 0 = mini player, 1 = full screen).
public enum NowPlayingDrag {
    /// Open fraction while dragging. `translationY` is the finger travel (negative = up).
    public static func progress(startOpen: Bool, translationY: Double, height: Double) -> Double {
        guard height > 0 else { return startOpen ? 1 : 0 }
        let p = (startOpen ? 1 : 0) - translationY / height
        return min(1, max(0, p))
    }

    /// Whether the first movement is a vertical drag (vs a horizontal swipe).
    public static func isVertical(dx: Double, dy: Double) -> Bool { abs(dy) > abs(dx) * 1.2 }

    /// Release decision. `velocityY` in points/second (negative = up). A fast flick wins over distance.
    public static func shouldOpen(progress: Double, startOpen: Bool, velocityY: Double, flick: Double = 600) -> Bool {
        if velocityY <= -flick { return true }
        if velocityY >= flick { return false }
        // Distance rule: opening needs >35% travel; closing needs >35% travel back down.
        return startOpen ? progress > 0.65 : progress > 0.35
    }
}
