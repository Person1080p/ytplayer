#if os(iOS)
import Observation
import SwiftUI
import YTPCore

/// Live state of the Now Playing panel while a finger drags it. Owned by `RootView` and handed down through the
/// environment so the mini player (in each tab) and Now Playing can both drive it. Only `NowPlayingHost` reads
/// `dragY` in its body, so a drag frame re-renders the host alone; `AppModel` is touched on open/close only.
@MainActor
@Observable
final class NowPlayingPanel {
    /// Panel offset while dragging (0 = fully open, `height` = off screen below); nil when no finger is down.
    private(set) var dragY: Double?
    /// Full screen height including the safe areas, kept current by the host.
    @ObservationIgnored var height: Double = 2000
    /// Decided on the first movement of each drag: true = vertical (moves the panel), false = horizontal.
    @ObservationIgnored private var vertical: Bool?
    /// The on-screen mini player's cover (global), where the Now Playing artwork flies from and back to
    /// (`ArtworkFlightEffect`). Reported by the mini player; changes only when the mini player moves.
    var miniCover: CGRect?

    static let toggleAnimation = Animation.spring(response: 0.38, dampingFraction: 0.88)

    func changed(_ translation: CGSize, startOpen: Bool) {
        if vertical == nil {
            vertical = NowPlayingDrag.isVertical(dx: translation.width, dy: translation.height)
        }
        guard vertical == true else { return }
        let y = NowPlayingDrag.offset(startOpen: startOpen, translationY: translation.height, height: height)
        // The finger owns the panel: no implicit or inherited animation may fight it.
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) { dragY = y }
    }

    /// Release: settles open or closed with a spring that continues the finger's velocity. Returns false when the
    /// drag was horizontal, so the caller may treat it as a swipe.
    @discardableResult
    func ended(_ translation: CGSize, velocityY: Double, startOpen: Bool, model: AppModel, reduceMotion: Bool) -> Bool {
        let wasVertical = vertical == true
        vertical = nil
        guard wasVertical else { return false }
        let y = dragY ?? NowPlayingDrag.offset(startOpen: startOpen, translationY: translation.height, height: height)
        let open = NowPlayingDrag.shouldOpen(startOpen: startOpen, translationY: translation.height,
                                             velocityY: velocityY, height: height)
        // While rubber-banding the panel moves far slower than the finger, so do not inherit the finger's speed.
        let v = NowPlayingDrag.springVelocity(from: y, to: open ? 0 : height, velocity: y < 0 ? 0 : velocityY)
        let animation: Animation = reduceMotion
            ? .easeInOut(duration: 0.2)
            : .interpolatingSpring(mass: 1, stiffness: 230, damping: 30, initialVelocity: v)
        withAnimation(animation) {
            if model.nowPlayingOpen != open { model.nowPlayingOpen = open }
            dragY = nil
        }
        return true
    }

    /// Called when a drag's gesture state resets. Normally `onEnded` has already settled the panel; a drag the
    /// system cancelled (no `onEnded`) returns to its resting position. Checked one turn later so it can never
    /// pre-empt an `onEnded` that is still on its way.
    func settleIfInterrupted() {
        guard dragY != nil else { vertical = nil; return }
        Task { @MainActor in
            guard self.dragY != nil else { return }
            self.vertical = nil
            withAnimation(Self.toggleAnimation) { self.dragY = nil }
        }
    }

    func reset() {
        vertical = nil
        dragY = nil
    }

    /// Test hook for scripts/mac-sim-run.sh (`--panel F`): holds the panel `fraction` open as if a finger were
    /// dragging it, so a screenshot can show the artwork flight mid-way. Inert unless `-ytpPanelFraction` is passed.
    func holdForScreenshot() async {
        let fraction = UserDefaults.standard.double(forKey: "ytpPanelFraction")
        guard fraction > 0 else { return }
        try? await Task.sleep(for: .seconds(4))
        dragY = height * (1 - min(1, fraction))
    }
}

/// Attaches the panel drag to a view. Measured in the global space, so the translation stays stable while the
/// view it is attached to moves with the panel. Each attachment gets its own gesture state, which also catches
/// cancelled drags (no `onEnded`).
struct NowPlayingDragGesture: ViewModifier {
    let startOpen: Bool
    /// Recognise alongside the view's own gestures (the mini player's tap) instead of deferring to subviews.
    var simultaneous = false
    /// Horizontal swipe released, with its horizontal travel.
    var onSwipe: ((Double) -> Void)?

    @Environment(NowPlayingPanel.self) private var panel
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var active = false

    func body(content: Content) -> some View {
        let drag = DragGesture(minimumDistance: 8, coordinateSpace: .global)
            .updating($active) { _, state, _ in state = true }
            .onChanged { v in panel.changed(v.translation, startOpen: startOpen) }
            .onEnded { v in
                let moved = panel.ended(v.translation, velocityY: v.velocity.height, startOpen: startOpen,
                                        model: model, reduceMotion: reduceMotion)
                if !moved { onSwipe?(v.translation.width) }
            }
        Group {
            if simultaneous {
                content.simultaneousGesture(drag)
            } else {
                content.gesture(drag)
            }
        }
        .onChange(of: active) { _, now in
            if now, !startOpen { dismissKeyboard() }   // swiping Now Playing up: the search keyboard goes away
            if !now { panel.settleIfInterrupted() }
        }
    }
}

/// Custom Now Playing presentation (replaces the full-screen cover): a root overlay whose offset follows the
/// panel position (0 = open, full screen height = tucked behind the mini player). The content lays out inside the
/// safe area (status bar / Dynamic Island, home indicator); only the dim and the panel background extend under it.
struct NowPlayingHost: View {
    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player
    @Environment(NowPlayingPanel.self) private var panel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Full screen height (safe areas included): the closed offset that moves the panel entirely off screen.
    @State private var screenHeight: Double = 2000
    /// The panel's layout frame (global, inside the safe area), for the artwork flight.
    @State private var panelFrame: CGRect = .zero

    var body: some View {
        let h = screenHeight
        let y = panel.dragY ?? (model.nowPlayingOpen ? 0 : h)
        let p = NowPlayingDrag.progress(offset: y, height: h)
        ZStack {
            Color.black.opacity(0.45 * p).ignoresSafeArea().allowsHitTesting(false)
            if let item = player.queue.current {
                NowPlayingView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .coordinateSpace(.named(NowPlayingFlight.space))
                    .environment(\.nowPlayingFlight, NowPlayingFlight(offset: y, height: h, panel: panelFrame,
                                                                     miniCover: panel.miniCover, reduceMotion: reduceMotion))
                    .background { background(item.track, radius: min(40, (1 - p) * 240)) }
                    .scaleEffect(reduceMotion ? 1 : 1 - 0.08 * (1 - p), anchor: .top)
                    .offset(y: reduceMotion ? 0 : y)
                    .opacity(reduceMotion ? p : 1)
                    .accessibilityHidden(!model.nowPlayingOpen)
            }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { panelFrame = $0 }
        // Touches pass through while closed, including during a mini-player drag and the closing spring.
        .allowsHitTesting(model.nowPlayingOpen)
        .ignoresSafeArea(.keyboard)
        .background {
            GeometryReader { g in
                Color.clear
                    .onAppear { setHeight(g.size.height) }
                    .onChange(of: g.size.height) { _, new in setHeight(new) }
            }
            .ignoresSafeArea()
        }
        .preferredColorScheme(.dark)
        .task { await panel.holdForScreenshot() }
        .onChange(of: player.queue.current == nil) { _, none in
            if none { model.nowPlayingOpen = false; panel.reset() }
        }
        // Opening Now Playing by any route (mini player tap, a search result, CarPlay hand-off) closes a keyboard
        // left open by the screen underneath, e.g. Search.
        .onChange(of: model.nowPlayingOpen) { _, open in
            if open { dismissKeyboard() }
        }
    }

    /// The panel's surface: extends under the status bar and home indicator (plus a margin below for the rubber
    /// band and spring overshoot), rounded while it moves, and draggable wherever no control sits on top of it.
    private func background(_ track: Track, radius: Double) -> some View {
        ZStack {
            Theme.bg
            NowPlayingBackdrop(track: track)
        }
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .padding(.bottom, -120)
        .contentShape(Rectangle())
        .modifier(NowPlayingDragGesture(startOpen: true))
        .ignoresSafeArea()
    }

    private func setHeight(_ new: Double) {
        guard new > 0 else { return }
        panel.height = new
        if new != screenHeight { screenHeight = new }
    }
}
#endif
