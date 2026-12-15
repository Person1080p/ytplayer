#if os(iOS)
import SwiftUI

/// Animation tokens (docs/DESIGN.md). Every animation in the app picks one of these so motion feels the same
/// everywhere. All of them are springs except the fades; `Motion.resolved(_:reduceMotion:)` swaps any of them for a
/// short cross-fade when Reduce Motion is on.
enum Motion {
    /// Controls reacting to a touch: press-scale, thumb grow, symbol swaps. Quick, barely any overshoot.
    static let snappy = Animation.spring(response: 0.28, dampingFraction: 0.82)
    /// Content moving or changing size: titles sliding at a track change, the paused artwork, toasts.
    static let smooth = Animation.spring(response: 0.45, dampingFraction: 0.86)
    /// Playful confirmations (a like): visible overshoot.
    static let bouncy = Animation.spring(response: 0.36, dampingFraction: 0.6)
    /// Content arriving on screen for the first time (shelf reveal).
    static let reveal = Animation.spring(response: 0.6, dampingFraction: 0.9)
    /// Opacity-only changes: tab cross-fade, artwork cross-fade, skeleton to content.
    static let fade = Animation.easeInOut(duration: 0.25)
    /// A slower cross-fade for large imagery (Now Playing backdrop).
    static let crossfade = Animation.easeInOut(duration: 0.45)

    /// Scale a pressed card / glass button shrinks to.
    static let pressScale: CGFloat = 0.96
    /// Scale a pressed full-width row shrinks to (rows are wide, so less).
    static let rowPressScale: CGFloat = 0.98

    /// `animation`, or a short fade when Reduce Motion is on.
    static func resolved(_ animation: Animation, reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeInOut(duration: 0.2) : animation
    }
}

extension View {
    /// `animation(_:value:)` that falls back to a plain fade under Reduce Motion.
    func motion<V: Equatable>(_ animation: Animation, value: V) -> some View {
        modifier(MotionModifier(animation: animation, value: value))
    }
}

private struct MotionModifier<V: Equatable>: ViewModifier {
    let animation: Animation
    let value: V
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        content.animation(Motion.resolved(animation, reduceMotion: reduceMotion), value: value)
    }
}

// MARK: - Press feedback

/// Cards and rows: shrink a little while pressed, spring back on release (opacity dip under Reduce Motion).
struct PressScaleButtonStyle: ButtonStyle {
    var scale: CGFloat = Motion.pressScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed
        configuration.label
            .scaleEffect(pressed && !reduceMotion ? scale : 1)
            .opacity(enabled ? (pressed && reduceMotion ? 0.7 : 1) : 0.4)
            .animation(Motion.snappy, value: pressed)
    }
}

extension ButtonStyle where Self == PressScaleButtonStyle {
    /// Press-scale for cards (0.96).
    static var pressScale: PressScaleButtonStyle { PressScaleButtonStyle() }
    /// Press-scale for full-width rows (0.98).
    static var pressScaleRow: PressScaleButtonStyle { PressScaleButtonStyle(scale: Motion.rowPressScale) }
}

/// The same press-scale for views that use gestures instead of a `Button` (see `PressMenu`): feed it the pressing
/// state from a gesture. NEVER from `onLongPressGesture(...onPressingChanged:)` next to an `onTapGesture`: that long press claims the touch on touch-down and the tap never fires (1.0.60 regression: songs did not play).
struct PressedScale: ViewModifier {
    let pressed: Bool
    var scale: CGFloat = Motion.pressScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        content
            .scaleEffect(pressed && !reduceMotion ? scale : 1)
            .opacity(pressed && reduceMotion ? 0.7 : 1)
            .animation(Motion.snappy, value: pressed)
    }
}

// MARK: - Reveal once

/// Remembers which items already played their entrance, so a shelf fades in once per screen, not every time a lazy
/// stack re-creates it while scrolling. Keep one per screen model (it is a plain reference, not observed).
@MainActor
final class RevealTracker {
    private var seen: Set<String> = []
    /// True the first time an id is asked about.
    func firstAppearance(_ id: String) -> Bool { seen.insert(id).inserted }
    func hasSeen(_ id: String) -> Bool { seen.contains(id) }
    func reset() { seen.removeAll() }
}

/// Fade-and-rise entrance on first appearance (render-only: opacity + offset, so lazy-stack heights never change).
private struct RevealOnce: ViewModifier {
    let id: String
    let tracker: RevealTracker
    var delay: Double = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown: Bool?

    func body(content: Content) -> some View {
        // Hidden from the first frame only if it has never been revealed; a re-created view shows at once.
        let visible = shown ?? tracker.hasSeen(id)
        content
            .opacity(visible ? 1 : 0)
            .offset(y: visible || reduceMotion ? 0 : 18)
            .onAppear {
                guard shown == nil else { return }
                guard tracker.firstAppearance(id) else { shown = true; return }
                withAnimation(Motion.resolved(Motion.reveal, reduceMotion: reduceMotion).delay(delay)) { shown = true }
            }
    }
}

extension View {
    /// Fade-and-rise in the first time `id` appears (per `tracker`).
    func revealOnce(id: String, tracker: RevealTracker, delay: Double = 0) -> some View {
        modifier(RevealOnce(id: id, tracker: tracker, delay: delay))
    }

    /// Horizontal shelf cards ease down a touch in scale and opacity as they leave the visible area.
    func shelfScrollTransition() -> some View {
        modifier(ShelfScrollTransition())
    }
}

private struct ShelfScrollTransition: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        let still = reduceMotion
        return content.scrollTransition(.interactive, axis: .horizontal) { view, phase in
            view
                .scaleEffect(phase.isIdentity || still ? 1 : 0.93, anchor: .bottom)
                .opacity(phase.isIdentity ? 1 : 0.55)
        }
    }
}

// MARK: - Skeletons

/// Moving highlight across a placeholder (static under Reduce Motion).
private struct Shimmer: ViewModifier {
    var active = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase: CGFloat = -1

    func body(content: Content) -> some View {
        if active && !reduceMotion {
            content
                .overlay {
                    GeometryReader { g in
                        LinearGradient(colors: [.clear, .white.opacity(0.09), .clear], startPoint: .leading, endPoint: .trailing)
                            .frame(width: g.size.width * 0.8)
                            .offset(x: phase * g.size.width * 1.4)
                    }
                    .mask(content)
                    .allowsHitTesting(false)
                }
                .onAppear {
                    withAnimation(.linear(duration: 1.3).repeatForever(autoreverses: false)) { phase = 1 }
                }
        } else {
            content
        }
    }
}

extension View {
    /// Skeleton shimmer for loading placeholders.
    func shimmer(active: Bool = true) -> some View { modifier(Shimmer(active: active)) }
}

/// A grey placeholder block (rounded), for skeletons.
struct SkeletonBlock: View {
    var width: CGFloat?
    var height: CGFloat
    var radius: CGFloat = 8
    var body: some View {
        RoundedRectangle(cornerRadius: radius, style: .continuous).fill(Theme.bg3)
            .frame(width: width, height: height)
    }
}

/// Loading placeholder shaped like a Home shelf: title bar and a row of cards.
struct SkeletonShelf: View {
    var cards = 3
    var cardWidth: CGFloat = 148
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SkeletonBlock(width: 180, height: 18, radius: 6)
            HStack(alignment: .top, spacing: 14) {
                ForEach(0..<cards, id: \.self) { _ in
                    VStack(alignment: .leading, spacing: 8) {
                        SkeletonBlock(width: cardWidth, height: cardWidth)
                        SkeletonBlock(width: cardWidth * 0.8, height: 12, radius: 4)
                        SkeletonBlock(width: cardWidth * 0.5, height: 10, radius: 4)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .clipped()
        }
        .padding(.top, 8).padding(.bottom, 26)
        .shimmer()
        .accessibilityHidden(true)
    }
}

/// Loading placeholder shaped like a list of track rows (48 pt cover, two text lines).
struct SkeletonRows: View {
    var count = 6
    var round = false
    var body: some View {
        VStack(spacing: 0) {
            ForEach(0..<count, id: \.self) { i in
                HStack(spacing: 12) {
                    SkeletonBlock(width: 48, height: 48, radius: round ? 24 : 8)
                    VStack(alignment: .leading, spacing: 8) {
                        SkeletonBlock(width: 150 + CGFloat((i * 37) % 70), height: 13, radius: 4)
                        SkeletonBlock(width: 90 + CGFloat((i * 23) % 50), height: 10, radius: 4)
                    }
                    Spacer(minLength: 0)
                }
                .padding(4).frame(minHeight: 60)
            }
        }
        .shimmer()
        .accessibilityHidden(true)
    }
}

/// Loading placeholder for a grid of cards (Browse grids).
struct SkeletonGrid: View {
    var count = 6
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 14, alignment: .top)], alignment: .leading, spacing: 18) {
            ForEach(0..<count, id: \.self) { _ in
                VStack(alignment: .leading, spacing: 8) {
                    SkeletonBlock(height: 140)
                    SkeletonBlock(width: 100, height: 12, radius: 4)
                    SkeletonBlock(width: 60, height: 10, radius: 4)
                }
            }
        }
        .shimmer()
        .accessibilityHidden(true)
    }
}

/// Blurred, darkened artwork that bleeds up under the navigation bar and fades into the page colour: the hero
/// backdrop of detail pages (use as `.background(alignment: .top) { HeroBackdrop(src:) }`).
struct HeroBackdrop: View {
    let src: String?
    var height: CGFloat = 360
    var body: some View {
        ZStack {
            if let src, !src.isEmpty {
                CoverView(src: src, size: 220, radius: 0)
                    .scaleEffect(2.2).blur(radius: 60).saturation(1.6).opacity(0.55)
            }
        }
        .frame(maxWidth: .infinity).frame(height: height).clipped()
        .mask(LinearGradient(colors: [.black, .black.opacity(0.6), .clear], startPoint: .top, endPoint: .bottom))
        .ignoresSafeArea(edges: .top)
        .animation(Motion.crossfade, value: src)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - Tab cross-fade

/// The selected tab fades in instead of appearing at once (instant under Reduce Motion).
struct TabCrossFade: ViewModifier {
    let selected: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        content
            .opacity(selected || reduceMotion ? 1 : 0)
            .animation(reduceMotion ? nil : Motion.fade, value: selected)
    }
}
#endif
