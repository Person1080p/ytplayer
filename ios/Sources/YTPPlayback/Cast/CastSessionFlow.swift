import Foundation

/// What the player does when a Cast session comes or goes.
public enum CastFlowAction: Equatable, Sendable {
    /// Pause the phone's own audio and load the current song on the receiver at the same spot (keeping play/pause).
    case switchToCast(device: String)
    /// Back to the phone's own player at the receiver's last position. `pause`: the session was lost (not ended by
    /// the user), so the phone doesn't suddenly start playing out loud.
    case switchToLocal(pause: Bool)
}

/// The local ↔ cast hand-off (pure; unit-tested on Linux). The session itself is the Cast SDK's; this decides when the
/// player follows it.
public struct CastSessionFlow: Equatable, Sendable {
    public enum Connection: Equatable, Sendable {
        case idle
        case connecting(device: String)
        case connected(device: String)
    }

    public private(set) var connection: Connection = .idle
    /// The player plays on the receiver (the cast backend is the active one).
    public private(set) var routedToCast = false
    private var stopRequested = false

    public init() {}

    public var deviceName: String? {
        switch connection {
        case .idle: return nil
        case .connecting(let d), .connected(let d): return d
        }
    }

    /// The user picked a device.
    public mutating func connecting(device: String) -> [CastFlowAction] {
        if case .connected(let d) = connection, d == device { return [] }
        connection = .connecting(device: device)
        return []
    }

    /// The SDK reports a connected session (also one it resumed by itself, or one that moved to another device).
    public mutating func connected(device: String) -> [CastFlowAction] {
        let previous = connection
        connection = .connected(device: device)
        stopRequested = false
        if routedToCast {
            // Same device: nothing to do. Another device: the song is loaded there at the same spot.
            return previous == .connected(device: device) ? [] : [.switchToCast(device: device)]
        }
        routedToCast = true
        return [.switchToCast(device: device)]
    }

    /// The user chose "stop casting" / "this iPhone".
    public mutating func userStop() {
        stopRequested = true
    }

    /// The session ended, failed to start, or was lost.
    public mutating func disconnected() -> [CastFlowAction] {
        let wasRouted = routedToCast
        let byUser = stopRequested
        connection = .idle
        routedToCast = false
        stopRequested = false
        return wasRouted ? [.switchToLocal(pause: !byUser)] : []
    }

    /// Whether the phone keeps a silent audio loop running (so iOS keeps the app, its Cast connection and the lock
    /// screen controls alive in the background): while the receiver plays or is about to.
    public static func keepAlive(routedToCast: Bool, playIntent: Bool) -> Bool {
        routedToCast && playIntent
    }
}

/// The receiver's media state, as the cast backend sees it each poll.
public struct CastReceiverStatus: Equatable, Sendable {
    public enum PlayerState: Int, Sendable {
        case unknown = 0, idle = 1, playing = 2, paused = 3, buffering = 4, loading = 5
    }

    public enum IdleReason: Int, Sendable {
        case none = 0, finished = 1, cancelled = 2, interrupted = 3, error = 4
    }

    /// The content id of the media the status is about (the URL that was loaded).
    public var contentID: String?
    public var state: PlayerState
    public var idleReason: IdleReason
    public var position: Double
    public var duration: Double?

    public init(contentID: String?, state: PlayerState, idleReason: IdleReason = .none, position: Double = 0, duration: Double? = nil) {
        self.contentID = contentID; self.state = state; self.idleReason = idleReason; self.position = position; self.duration = duration
    }
}

/// Turns receiver statuses into the player's backend events for one loaded song (pure; the cast backend feeds it).
public struct CastStatusTracker: Equatable, Sendable {
    public enum Event: Equatable, Sendable {
        case ready(duration: Double?)
        case playing
        /// Paused on the receiver. `byReceiver`: not asked for by the phone (the TV remote, another sender).
        case paused(byReceiver: Bool)
        case waiting
        case time(Double)
        case ended
        case failed(String)
        /// The media was replaced or stopped from elsewhere (another sender, the receiver's own UI).
        case stoppedElsewhere
    }

    public let contentID: String
    private var seenOurs = false
    private var lastState: CastReceiverStatus.PlayerState?
    private var finished = false
    /// Seconds without a status for our media after the load before it counts as failed.
    public static let loadTimeout: Double = 25
    private let loadedAt: Double

    public init(contentID: String, loadedAt: Double) {
        self.contentID = contentID
        self.loadedAt = loadedAt
    }

    public var isFinished: Bool { finished }

    /// `wantsPlay`: the phone asked to play (a pause then isn't the phone's own). `now`: seconds, any clock.
    public mutating func update(_ status: CastReceiverStatus?, wantsPlay: Bool, now: Double) -> [Event] {
        guard !finished else { return [] }
        guard let status, status.contentID == contentID else {
            if seenOurs, let status, status.contentID != nil, status.contentID != contentID {
                // Something else is playing on the receiver now.
                finished = true
                return [.stoppedElsewhere]
            }
            if !seenOurs, now - loadedAt > Self.loadTimeout {
                finished = true
                return [.failed("The Cast device didn't start the song")]
            }
            return []
        }
        var out: [Event] = []
        if !seenOurs, status.state != .idle, status.state != .unknown {
            seenOurs = true
            out.append(.ready(duration: status.duration.flatMap { $0 > 0 && $0.isFinite ? $0 : nil }))
        }
        if status.state == .idle {
            // An idle status for our media before it ever played is the receiver refusing it.
            switch status.idleReason {
            case .finished where seenOurs:
                finished = true
                out.append(.ended)
            case .error:
                finished = true
                out.append(.failed("The Cast device couldn't play this song"))
            case .cancelled, .interrupted:
                if seenOurs {
                    finished = true
                    out.append(.stoppedElsewhere)
                }
            default:
                if !seenOurs, now - loadedAt > Self.loadTimeout {
                    finished = true
                    out.append(.failed("The Cast device didn't start the song"))
                }
            }
            lastState = status.state
            return out
        }
        seenOurs = true
        if status.state != lastState {
            switch status.state {
            case .playing: out.append(.playing)
            case .paused: out.append(.paused(byReceiver: wantsPlay))
            case .buffering, .loading: out.append(.waiting)
            default: break
            }
            lastState = status.state
        }
        if status.state == .playing || status.state == .paused {
            out.append(.time(max(0, status.position)))
        }
        return out
    }
}
