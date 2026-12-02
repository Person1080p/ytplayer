#if os(iOS)
import SwiftUI
import YTPCore
import YTPPlayback

/// Now Playing seek bar (spec-ui 5.3). 44 pt touch target, seeks on release. It shows the drag position while pressed
/// and the player's position otherwise: the engine pins that to the seek target from the release until the player
/// is at the new spot (`PlayerStateMachine.seekTarget`), so the bar keeps no pin of its own (an extra pin here held
/// the target for up to 4 s once playback had moved on, the "stuck for 2 seconds" glitch).
///
/// The time labels: elapsed on the left; total length or time remaining on the right. A tap on either label
/// toggles the right one (persisted, `ytp.showRemaining`); VoiceOver gets the same toggle as a named action.
struct SeekBar: View {
    let position: Double
    let duration: Double
    let buffered: [ClosedRange<Double>]
    var fill: Color = Theme.text
    var showTimes = true
    let onSeek: (Double) -> Void

    @GestureState private var drag: Double?
    @AppStorage(PlaybackClock.showRemainingKey) private var showRemaining = false

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geo in
                let shown = displayed
                let w = max(1, geo.size.width)
                let frac = duration > 0 ? min(1, max(0, shown / duration)) : 0
                let pressed = drag != nil
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.line).frame(height: pressed ? 6 : 4)
                    ForEach(Array(buffered.enumerated()), id: \.offset) { _, r in
                        if duration > 0 {
                            let s = min(1, max(0, r.lowerBound / duration)), e = min(1, max(0, r.upperBound / duration))
                            Capsule().fill(Theme.seekBuffered).frame(width: max(0, (e - s) * w), height: pressed ? 6 : 4)
                                .offset(x: s * w)
                        }
                    }
                    Capsule().fill(fill).frame(width: frac * w, height: pressed ? 6 : 4)
                    Circle().fill(fill).frame(width: 14, height: 14)
                        .scaleEffect(pressed ? 1.1 : 0.85)
                        .offset(x: min(max(0, frac * w - 7), w - 14))
                    if let d = drag, duration > 0 {
                        Text(Format.time(d)).font(.ytp(12).monospacedDigit()).foregroundStyle(Theme.text)
                            .padding(.vertical, 3).padding(.horizontal, 8)
                            .background(RoundedRectangle(cornerRadius: 6).fill(Theme.bg3))
                            .position(x: min(max(20, frac * w), w - 20), y: -8)
                    }
                }
                .frame(width: w, height: 44, alignment: .leading)
                .contentShape(Rectangle())
                .animation(.easeOut(duration: 0.12), value: pressed)
                .highPriorityGesture(
                    DragGesture(minimumDistance: 0)
                        .updating($drag) { value, state, _ in
                            guard duration > 0 else { return }
                            state = min(duration, max(0, Double(value.location.x / w) * duration))
                        }
                        .onEnded { value in
                            guard duration > 0 else { return }
                            // Synchronous: the engine pins the target before this frame renders, so the thumb
                            // never flashes back to the old spot when the drag state resets.
                            onSeek(min(duration, max(0, Double(value.location.x / w) * duration)))
                        }
                )
            }
            .frame(height: 44)
            .padding(.vertical, -8)
            .zIndex(1)
            if showTimes {
                // Layout: the row is 12 pt text plus 6 pt above and below (it used to be 6 pt top padding only), so
                // Now Playing grows by 6 pt, which the artwork's GeometryReader absorbs. The bar's touch area
                // overlaps the top 2 pt of this row; the rest of the row is the toggle's.
                HStack {
                    Text(PlaybackClock.elapsed(displayed, duration: duration))
                    Spacer()
                    Text(PlaybackClock.trailing(position: displayed, duration: duration, showRemaining: showRemaining))
                }
                .font(.ytp(12).monospacedDigit()).foregroundStyle(Theme.muted)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
                .onTapGesture { showRemaining.toggle() }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Seek")
        .accessibilityValue(PlaybackClock.accessibilityValue(position: displayed, duration: duration, showRemaining: showRemaining))
        .accessibilityAdjustableAction { dir in
            guard duration > 0 else { return }
            let t = dir == .increment ? displayed + 5 : displayed - 5
            onSeek(min(duration, max(0, t)))
        }
        .accessibilityAction(named: showRemaining ? "Show total length" : "Show time remaining") { showRemaining.toggle() }
    }

    /// The drag position while pressed, else the player's (pinned) position.
    private var displayed: Double { drag ?? position }
}
#endif
