#if os(iOS)
import AVFoundation
import Foundation

/// `AVAudioSession`: category `.playback` / mode `.default`, activated on the first play; interruptions (pause on
/// begin, resume on end only with `.shouldResume`), route changes (pause when headphones go away), media services
/// reset (rebuild the player and reload at the same position) (spec-playback 1.10).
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
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [])
        } catch {
            print("[warn] audio session category: \(error)")
        }
        let nc = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        observers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) { [weak self] note in
            let info = note.userInfo ?? [:]
            let type = (info[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init(rawValue:))
            let options = (info[AVAudioSessionInterruptionOptionKey] as? UInt).map(AVAudioSession.InterruptionOptions.init(rawValue:)) ?? []
            MainActor.assumeIsolated {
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
                if reason == .oldDeviceUnavailable { self?.onOldDeviceUnavailable?() }
            }
        })
        observers.append(nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: session, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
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

    /// Activates the session (first play, and again after an interruption).
    func activate() {
        configure()
        guard !active else { return }
        do {
            try AVAudioSession.sharedInstance().setActive(true)
            active = true
        } catch {
            print("[warn] audio session activate: \(error)")
        }
    }
}
#endif
