#if os(iOS)
import AVFoundation
import Foundation
import Observation
import YTPCore
import YTPPlayback

/// A Google Cast device found on the local network.
struct CastDevice: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let model: String?
}

/// Google Cast for the player: discovery, the session (started from the output picker), the receiver's media and
/// volume, the phone's file server for the receiver, and the keep-alive that holds the app (and so the session and
/// the lock screen controls) while the phone is locked. The player follows the session through `onFlow`
/// (`CastSessionFlow`: local → cast at the same spot, cast → local where the receiver was).
@MainActor
@Observable
final class CastController {
    /// GoogleCast.framework is in this build (the device IPA; not the simulator build). Cheap: no dlopen.
    static let bundled: Bool = Bundle.main.privateFrameworksPath.map {
        FileManager.default.fileExists(atPath: $0 + "/GoogleCast.framework/GoogleCast")
    } ?? false

    private(set) var devices: [CastDevice] = []
    private(set) var flow = CastSessionFlow()
    /// The receiver's volume, 0...1 (nil until a session reports it).
    private(set) var volume: Float?
    private(set) var discovering = false
    /// Set when the SDK couldn't be loaded (shown in the picker instead of the device list).
    private(set) var problem: String?

    /// The player's hand-off (set by `PlayerEngine`).
    @ObservationIgnored var onFlow: ((CastFlowAction) -> Void)?
    /// Artwork for the receiver: a thumbnail reference → a URL (set by `PlayerEngine`).
    @ObservationIgnored var artworkURL: (String?) async -> URL? = { _ in nil }
    /// Whether the player wants playback (for the keep-alive).
    @ObservationIgnored var playIntent: () -> Bool = { false }

    @ObservationIgnored private var sdk: GoogleCastSDK?
    @ObservationIgnored private var context: GCKCastContextAPI?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var discoveryUsers = 0
    @ObservationIgnored private var lastConnection = 0
    @ObservationIgnored private var connectingSince: Date?
    @ObservationIgnored let server = CastHTTPServer()
    @ObservationIgnored private let keepAlive = SilentKeepAlive()

    var available: Bool { Self.bundled && problem == nil }
    var isCasting: Bool { flow.routedToCast }
    var deviceName: String? { flow.deviceName }
    var isConnecting: Bool {
        if case .connecting = flow.connection { return true }
        return false
    }

    // MARK: SDK + polling

    /// Loads the SDK and the shared context once.
    @discardableResult
    private func prepare() -> Bool {
        if context != nil { return true }
        guard Self.bundled else { return false }
        guard let sdk = GoogleCastSDK.load(), let ctx = sdk.context() else {
            problem = "Google Cast isn't available in this build" + (GoogleCastSDK.unavailableReason.map { " (\($0))" } ?? "")
            Log.warn("cast: \(problem ?? "")")
            return false
        }
        self.sdk = sdk
        context = ctx
        Log.info("cast: Google Cast SDK \(sdk.version) ready (Default Media Receiver)")
        let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        return true
    }

    /// The output picker is showing: look for devices (this is what asks for the Local Network permission).
    func beginDiscovery() {
        guard prepare(), let ctx = context else { return }
        discoveryUsers += 1
        guard discoveryUsers == 1 else { return }
        let d = GCK.discovery(ctx.discoveryManager)
        d.passiveScan = false
        d.startDiscovery()
        discovering = true
        refreshDevices()
    }

    func endDiscovery() {
        guard discoveryUsers > 0 else { return }
        discoveryUsers -= 1
        guard discoveryUsers == 0, let ctx = context else { return }
        // Keep the list for the session's device; stop the active scan (battery, multicast traffic).
        GCK.discovery(ctx.discoveryManager).stopDiscovery()
        discovering = false
    }

    private func poll() {
        guard let ctx = context else { return }
        if discovering { refreshDevices() }
        let manager = GCK.sessions(ctx.sessionManager)
        let state = manager.connectionState
        if state != lastConnection {
            lastConnection = state
            switch state {
            case 2:  // connected
                connectingSince = nil
                let name = manager.currentCastSession.map { GCK.device(GCK.session($0).device).friendlyName ?? "Cast device" } ?? "Cast device"
                Log.info("cast: connected to \(name)")
                Task { _ = await server.start() }
                apply(flow.connected(device: name))
            case 0:  // disconnected
                connectingSince = nil
                Log.info("cast: session ended")
                server.stop()
                volume = nil
                apply(flow.disconnected())
            default:
                break
            }
        }
        if state == 2, let s = manager.currentCastSession {
            let session = GCK.session(s)
            let v = session.currentDeviceVolume
            if v.isFinite, volume != v { volume = v }
            // The session moved to another device (or connected after a switch): the player follows.
            let name = GCK.device(session.device).friendlyName ?? "Cast device"
            if flow.connection != .connected(device: name) { apply(flow.connected(device: name)) }
        }
        // A connect that never completes (the device went away) gives up.
        if let since = connectingSince, Date().timeIntervalSince(since) > 30, state != 2 {
            connectingSince = nil
            _ = manager.endSessionAndStopCasting(true)
            apply(flow.disconnected())
        }
        keepAlive.set(CastSessionFlow.keepAlive(routedToCast: flow.routedToCast, playIntent: playIntent()))
    }

    private func refreshDevices() {
        guard let ctx = context else { return }
        let d = GCK.discovery(ctx.discoveryManager)
        var list: [CastDevice] = []
        let n = d.deviceCount
        if n > 0 {
            for i in 0..<n {
                let dev = GCK.device(d.device(at: i))
                list.append(CastDevice(id: dev.uniqueID, name: dev.friendlyName ?? dev.modelName ?? "Cast device", model: dev.modelName))
            }
        }
        list.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        if list != devices { devices = list }
    }

    private func apply(_ actions: [CastFlowAction]) {
        for a in actions { onFlow?(a) }
    }

    // MARK: session

    func connect(_ device: CastDevice) {
        guard prepare(), let ctx = context else { return }
        let d = GCK.discovery(ctx.discoveryManager)
        let n = d.deviceCount
        guard n > 0, let obj = (0..<n).map({ d.device(at: $0) }).first(where: { GCK.device($0).uniqueID == device.id }) else { return }
        let manager = GCK.sessions(ctx.sessionManager)
        if manager.connectionState == 2 {
            if flow.deviceName == device.name { return }
            // Another device: the current session ends first (the player keeps playing and moves on with it).
            flow.userStop()
            _ = manager.endSessionAndStopCasting(true)
        }
        apply(flow.connecting(device: device.name))
        connectingSince = Date()
        if !manager.startSession(with: obj) {
            connectingSince = nil
            apply(flow.disconnected())
            Log.warn("cast: couldn't start a session with \(device.name)")
        }
    }

    /// Stop casting (the receiver app closes) and continue on the phone.
    func stopCasting() {
        guard let ctx = context else { return }
        flow.userStop()
        _ = GCK.sessions(ctx.sessionManager).endSessionAndStopCasting(true)
    }

    func setVolume(_ v: Float) {
        guard let s = castSession else { return }
        volume = v
        _ = GCK.session(s).setDeviceVolume(max(0, min(1, v)))
    }

    private var castSession: AnyObject? {
        guard let ctx = context else { return nil }
        let m = GCK.sessions(ctx.sessionManager)
        return m.connectionState == 2 ? m.currentCastSession : nil
    }

    var isConnected: Bool { castSession != nil }

    private var mediaClient: GCKRemoteMediaClientAPI? {
        castSession.flatMap { GCK.session($0).remoteMediaClient }.map(GCK.media)
    }

    // MARK: media (for CastBackend)

    /// The URL the receiver loads for `fetch` (a served file / proxy URL registered for this session).
    func url(for fetch: CastFetch, name: String, mime: String) async -> URL? {
        switch fetch {
        case .direct(let url):
            return url
        case .servedFile(let file):
            guard await server.start() != nil else { return nil }
            return server.url(forPath: server.registry.register(.file(file, mime: mime), name: name))
        case .proxied(let url, let headers):
            guard await server.start() != nil else { return nil }
            return server.url(forPath: server.registry.register(.proxy(url, headers: headers, mime: mime), name: name))
        }
    }

    /// Only the songs still in play keep their server URLs.
    func keepServed(_ urls: [URL]) {
        server.registry.retain(onlyPaths: Set(urls.map(\.path)))
    }

    func load(_ media: GoogleCastSDK.Media, autoplay: Bool, startAt: Double) -> Bool {
        guard let sdk, let client = mediaClient, let request = sdk.loadRequest(media, autoplay: autoplay, startAt: startAt) else { return false }
        _ = client.loadMedia(with: request)
        return true
    }

    func play() { _ = mediaClient?.play() }

    func pause() { _ = mediaClient?.pause() }

    func stopMedia() { _ = mediaClient?.stop() }

    func seek(to seconds: Double, resume: Bool?) {
        guard let sdk, let client = mediaClient, let options = sdk.seekOptions(to: seconds, resume: resume) else { return }
        _ = client.seek(with: options)
    }

    /// The receiver's media status (nil without a session or before the first status).
    func receiverStatus() -> CastReceiverStatus? {
        guard let client = mediaClient, let statusObj = client.mediaStatus else { return nil }
        let s = GCK.status(statusObj)
        let info = s.mediaInformation.map(GCK.info)
        let state = CastReceiverStatus.PlayerState(rawValue: s.playerState) ?? .unknown
        // The SDK extrapolates the position between status messages while playing.
        let position = state == .playing ? client.approximateStreamPosition() : s.streamPosition
        let d = info?.streamDuration
        return CastReceiverStatus(contentID: info?.contentID, state: state,
                                  idleReason: CastReceiverStatus.IdleReason(rawValue: s.idleReason) ?? .none,
                                  position: position.isFinite ? position : 0, duration: d.flatMap { $0.isFinite && $0 > 0 ? $0 : nil })
    }
}

/// A silent, looping audio player: while the receiver plays, iOS keeps a background app with playing audio running,
/// so the Cast connection, the lock screen controls and the move to the next song keep working with the phone
/// locked. Rendered at volume 0 on the phone's own route.
@MainActor
final class SilentKeepAlive {
    private var player: AVAudioPlayer?

    func set(_ on: Bool) {
        if on {
            if player == nil {
                player = try? AVAudioPlayer(data: Self.silentWAV())
                player?.numberOfLoops = -1
                player?.volume = 0
                player?.prepareToPlay()
            }
            if let p = player, !p.isPlaying {
                try? AVAudioSession.sharedInstance().setActive(true)
                p.play()
                Log.info("cast: keep-alive on")
            }
        } else if let p = player, p.isPlaying {
            p.stop()
            Log.info("cast: keep-alive off")
        }
    }

    /// One second of 8 kHz 16-bit mono silence.
    static func silentWAV() -> Data {
        let rate: UInt32 = 8000, samples: UInt32 = 8000
        let dataBytes = samples * 2
        var d = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + dataBytes)
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1); u32(rate); u32(rate * 2); u16(2); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(dataBytes)
        d.append(Data(count: Int(dataBytes)))
        return d
    }
}
#endif
