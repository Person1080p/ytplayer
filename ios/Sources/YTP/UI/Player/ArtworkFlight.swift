#if os(iOS)
import SwiftUI

/// The mini player's cover growing into the Now Playing artwork (and back), Apple Music style.
///
/// A `matchedGeometryEffect` only animates between two discrete states, but the panel also follows the finger
/// (`NowPlayingDragGesture`), so the match is driven by the panel position instead: the big artwork is moved and
/// scaled from wherever the panel is towards the mini player's cover, in proportion to how closed the panel is. It
/// is an `Animatable` modifier on the panel offset, so a drag frame, the release spring and a tap toggle all land on
/// the same curve as the panel itself. At the closed end the artwork sits exactly on the mini cover and fades out.
struct NowPlayingFlight: Equatable {
    /// Coordinate space of the Now Playing content (inside the panel's own scale/offset).
    static let space = "ytp.nowPlaying"
    /// Corner radius of the mini player cover (screen points).
    static let miniRadius: CGFloat = 8
    /// Corner radius of the open artwork.
    static let openRadius: CGFloat = 16

    /// Panel offset (0 = open, `height` = closed) and the full screen height.
    var offset: Double = 0
    var height: Double = 2000
    /// The panel's untransformed frame (global): the area `NowPlayingView` lays out in.
    var panel: CGRect = .zero
    /// The mini player's cover (global), nil while no mini player is on screen.
    var miniCover: CGRect?
    /// No flight (and no panel scale) under Reduce Motion: the host cross-fades the panel instead.
    var reduceMotion = false
}

private struct NowPlayingFlightKey: EnvironmentKey {
    static let defaultValue = NowPlayingFlight()
}

extension EnvironmentValues {
    var nowPlayingFlight: NowPlayingFlight {
        get { self[NowPlayingFlightKey.self] }
        set { self[NowPlayingFlightKey.self] = newValue }
    }
}

/// Places the artwork (its natural, open frame is `natural`, in `NowPlayingFlight.space`) along the flight for the
/// current panel offset, and applies the playing/paused size and shadow (`paused` 0...1).
struct ArtworkFlightEffect: ViewModifier, Animatable {
    var offset: Double
    var paused: Double
    let flight: NowPlayingFlight
    let natural: CGRect

    nonisolated var animatableData: AnimatablePair<Double, Double> {
        get { AnimatablePair(offset, paused) }
        set { offset = newValue.first; paused = newValue.second }
    }

    func body(content: Content) -> some View {
        let t = transform
        // Paused artwork is a little smaller with a softer, closer shadow (only meaningful while open).
        let open = t.progress
        let pauseScale = 1 - 0.14 * paused * open
        content
            .clipShape(RoundedRectangle(cornerRadius: t.radius / max(0.05, pauseScale), style: .continuous))
            .shadow(color: .black.opacity((0.45 - 0.2 * paused) * open), radius: 28 - 16 * paused, y: 18 - 10 * paused)
            .scaleEffect(t.scale * pauseScale)
            .offset(x: t.dx, y: t.dy)
            .opacity(t.opacity)
    }

    private struct Transform {
        var dx: Double = 0, dy: Double = 0, scale: Double = 1, radius: Double = NowPlayingFlight.openRadius
        var opacity: Double = 1, progress: Double = 1
    }

    private var transform: Transform {
        let h = max(1, flight.height)
        let p = min(1, max(0, 1 - offset / h))
        var t = Transform(progress: p)
        guard !flight.reduceMotion, let mini = flight.miniCover, mini.width > 0, natural.width > 0,
              flight.panel.width > 0 else { return t }
        let panel = flight.panel
        // The panel's own transform (see NowPlayingHost): scale `s` about its top centre, then down by `offset`.
        let s = 1 - 0.08 * (1 - p)
        let ax = panel.midX, ay = panel.minY
        // The natural (open) artwork in global space, and where the panel carries it right now.
        let nx = panel.minX + natural.midX, ny = panel.minY + natural.midY
        let carriedX = ax + s * (nx - ax), carriedY = ay + s * (ny - ay) + offset
        let carriedW = s * natural.width
        // Target on screen: from the mini cover (p = 0) to the carried artwork (p = 1).
        let targetX = mini.midX + (carriedX - mini.midX) * p
        let targetY = mini.midY + (carriedY - mini.midY) * p
        let targetW = mini.width + (carriedW - mini.width) * p
        // Undo the panel transform to get the artwork's own offset and scale inside it.
        let localX = ax + (targetX - ax) / s, localY = ay + (targetY - offset - ay) / s
        t.scale = (targetW / s) / natural.width
        t.dx = localX - nx
        t.dy = localY - ny
        // Corner radius as seen on screen goes from the mini cover's to the open artwork's.
        let screenRadius = NowPlayingFlight.miniRadius + (NowPlayingFlight.openRadius - NowPlayingFlight.miniRadius) * p
        t.radius = screenRadius / max(0.01, s * t.scale)
        // Hidden at rest when closed; fades in over the first stretch of the travel (the mini cover is under it).
        t.opacity = min(1, p / 0.12)
        return t
    }
}
#endif
