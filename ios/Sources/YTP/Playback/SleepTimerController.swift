#if os(iOS)
import Foundation
import Observation
import YTPCore
import YTPPlayback

/// Manages the live sleep timer (countdown with smooth 10-second fade-out, or pause at end of current track).
@MainActor
@Observable
final class SleepTimerController {
    private(set) var mode: SleepTimerMode = .off
    private(set) var remainingText: String?
    private(set) var remainingSeconds: TimeInterval?

    var isActive: Bool { mode.isActive }

    /// Called during the final 10 seconds of a countdown with a smooth volume multiplier in `0...1`
    /// (and with `1.0` when cancelled, extended out of fade, or reset after expiration).
    @ObservationIgnored var onFadeVolume: ((Float) -> Void)?
    /// Called when the sleep timer reaches zero and playback should pause.
    @ObservationIgnored var onExpire: (() -> Void)?

    @ObservationIgnored private var state = SleepTimerState()
    @ObservationIgnored private var tickTask: Task<Void, Never>?
    @ObservationIgnored private var lastReportedVolume: Float = 1.0

    init() {}

    /// Starts a countdown sleep timer for `minutes` minutes. Passing `<= 0` cancels the timer.
    func set(minutes: Int) {
        if minutes <= 0 {
            cancel()
            return
        }
        let now = Date()
        state.start(minutes: minutes, now: now)
        publish(now: now)
        restoreVolumeIfNeeded(now: now)
        startTicking()
    }

    /// Adds `minutes` to the active countdown (or starts a new countdown if off / end-of-track).
    func extend(minutes: Int) {
        guard minutes > 0 else { return }
        let now = Date()
        state.extend(minutes: minutes, now: now)
        publish(now: now)
        restoreVolumeIfNeeded(now: now)
        startTicking()
    }

    /// Arms the timer to pause playback as soon as the current track finishes.
    func setEndOfTrack() {
        stopTicking()
        state.setEndOfTrack()
        publish(now: Date())
        setFadeVolume(1.0)
    }

    /// Cancels any active timer and restores playback volume to 1.0.
    func cancel() {
        stopTicking()
        state.cancel()
        publish(now: Date())
        setFadeVolume(1.0)
    }

    /// Call when a track ends. Returns `true` if the timer was armed for `.endOfTrack` and playback should pause.
    @discardableResult
    func handleTrackEnded() -> Bool {
        guard state.consumeTrackEnd() else { return false }
        stopTicking()
        publish(now: Date())
        setFadeVolume(1.0)
        return true
    }

    // MARK: - Internals

    private func startTicking() {
        stopTicking()
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let now = Date()
                if self.handleTick(now: now) {
                    return
                }
                // Tick faster during the final fade window for a silky-smooth volume ramp.
                let rem = self.state.remainingSeconds(now: now) ?? 60
                let stepMs: UInt64 = rem <= self.state.fadeDuration + 1.0 ? 100 : 1000
                try? await Task.sleep(for: .milliseconds(stepMs))
            }
        }
    }

    private func stopTicking() {
        tickTask?.cancel()
        tickTask = nil
    }

    /// Processes one tick. Returns `true` if the timer expired and the loop should exit.
    private func handleTick(now: Date) -> Bool {
        guard case .countdown = state.mode else {
            publish(now: now)
            return true
        }

        if state.consumeTickExpiration(now: now) {
            stopTicking()
            publish(now: now)
            setFadeVolume(0.0)
            onExpire?()
            // Restore volume right after pause so the next playback session starts at full volume.
            setFadeVolume(1.0)
            return true
        }

        let vol = state.fadeVolume(now: now)
        setFadeVolume(vol)
        publish(now: now)
        return false
    }

    private func publish(now: Date) {
        mode = state.mode
        remainingText = state.formattedRemaining(now: now)
        remainingSeconds = state.remainingSeconds(now: now)
    }

    private func restoreVolumeIfNeeded(now: Date) {
        setFadeVolume(state.fadeVolume(now: now))
    }

    private func setFadeVolume(_ volume: Float) {
        guard abs(volume - lastReportedVolume) >= 0.002 else { return }
        lastReportedVolume = volume
        onFadeVolume?(volume)
    }
}
#endif
