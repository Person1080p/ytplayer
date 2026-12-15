#if os(iOS)
import AVFoundation
import Foundation
import UIKit
import YTPPlayback

/// `AVAudioSession`: category `.playback` / mode `.default` / route sharing `.longFormAudio`, activated on the first play; interruptions (pause on
/// begin, resume on end only with `.shouldResume`), route changes (pause when headphones go away), media services
/// reset (rebuild the player and reload at the same position) (spec-playback 1.10). The session is never deactivated
/// by the app (not between tracks, not on pause): only the system does that, for an interruption.
@MainActor
final class AudioSessionController {
    var onInterruptionBegan: (() -> Void)?
    var onInterruptionEnded: ((_ shouldResume: Bool) -> Void)?
    var onOldDeviceUnavailable: (() -> Void)?
    var onMediaServicesReset: (() -> Void)?

    private var observers: [NSObjectProtocol] = []
    private var configured = false
    private(set) var active = false

    func configure() {
        guard !configured else { return }
        configured = true
        do {
            // Long-form audio (music): AirPlay 2 routing, so the song goes to a HomePod / Apple TV / multi-room group
            // with YTP shown as the Now Playing app there, and the route picker offers the long-form routes. The
            // audio is still rendered on the phone (resource loader, cache, files all work over AirPlay). This
            // policy takes no options, which this session never used anyway.
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, policy: .longFormAudio, options: [])
        } catch {
            print("[warn] audio session category (long-form): \(error)")
            do {
                try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [])
            } catch {
                print("[warn] audio session category: \(error)")
            }
        }
        let nc = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        observers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) { [weak self] note in
            let info = note.userInfo ?? [:]
            let type = (info[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init(rawValue:))
            let options = (info[AVAudioSessionInterruptionOptionKey] as? UInt).map(AVAudioSession.InterruptionOptions.init(rawValue:)) ?? []
            MainActor.assumeIsolated {
                PlaybackTrace.record("session", "interruption \(type == .began ? "began" : type == .ended ? "ended" : "?")"
                    + (type == .ended ? " shouldResume \(options.contains(.shouldResume))" : ""))
                switch type {
                case .began?:
                    // The system deactivated the session: the next play must activate it again.
                    self?.active = false
                    self?.onInterruptionBegan?()
                case .ended?: self?.onInterruptionEnded?(options.contains(.shouldResume))
                default: break
                }
            }
        })
        observers.append(nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: .main) { [weak self] note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt).flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
            MainActor.assumeIsolated {
                let out = AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType.rawValue).joined(separator: ",")
                PlaybackTrace.record("session", "route change reason \(reason.map { String($0.rawValue) } ?? "?") → \(out)")
                if reason == .oldDeviceUnavailable { self?.onOldDeviceUnavailable?() }
            }
        })
        observers.append(nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: session, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                PlaybackTrace.record("session", "media services were reset")
                guard let self else { return }
                self.configured = false
                self.active = false
                for o in self.observers { NotificationCenter.default.removeObserver(o) }
                self.observers = []
                self.configure()
                self.onMediaServicesReset?()
            }
        })
    }

    /// Activation failures, for the in-app debug log.
    var onActivationError: ((String) -> Void)?

    /// Activates the session on every play. The flag isn't trusted: iOS can deactivate a suspended app's session
    /// without an interruption notification (another app took the audio while we were frozen), and a play that skips
    /// `setActive` then stays silent. Activating an active session is cheap. Never deactivated by the app, so the
    /// other app isn't told to resume (no `notifyOthersOnDeactivation`) and YTP stays the Now Playing app.
    func activate() {
        configure()
        do {
            try AVAudioSession.sharedInstance().setActive(true)
            if !active { PlaybackTrace.record("session", "activated") }
            active = true
        } catch {
            active = false
            PlaybackTrace.record("session", "activate failed: \(PlaybackTrace.describe(error))")
            print("[warn] audio session activate: \(error)")
            onActivationError?(error.localizedDescription)
        }
    }
}

/// A `UIApplication` background task held while playback is wanted but no audio is coming out: a track boundary that
/// has to load, the queue hop after a song ended, a reload at the same spot, a stall. iOS suspends a background app
/// whose audio stopped within moments, before it could start the next item; the task keeps the engine running (up
/// to the time iOS allows) until audio flows again. After it expires it isn't begun again for the same gap.
@MainActor
final class PlaybackBackgroundTask {
    private var id: UIBackgroundTaskIdentifier = .invalid
    private var expiredInThisGap = false

    func update(needed: Bool) {
        guard needed else {
            expiredInThisGap = false
            end()
            return
        }
        guard id == .invalid, !expiredInThisGap else { return }
        id = UIApplication.shared.beginBackgroundTask(withName: "ytp.playback.transition") { [weak self] in
            MainActor.assumeIsolated {
                PlaybackTrace.record("bgtask", "EXPIRED (iOS ran out of background time for this gap)")
                self?.expiredInThisGap = true
                self?.end()
            }
        }
        let left = UIApplication.shared.backgroundTimeRemaining
        PlaybackTrace.record("bgtask", "begin \(id == .invalid ? "REFUSED" : "ok")" + (left < 1e6 ? " · \(Int(left)) s left" : ""))
    }

    var isHeld: Bool { id != .invalid }

    private func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
        PlaybackTrace.record("bgtask", "end")
    }
}
#endif
