#if os(iOS)
import Foundation
import Observation
import UIKit
import YTPCore
#if canImport(WatchConnectivity)
import WatchConnectivity
#endif

/// `WatchConnectivity` bridge pushing current playback state + compact artwork to a paired Apple Watch
/// and handling incoming play/pause/next/previous/like/queue-jump commands from the Watch.
@MainActor
@Observable
final class WatchBridge: NSObject {
    static let shared = WatchBridge()

    private(set) var isSupported = false
    private(set) var isPaired = false
    private(set) var isWatchAppInstalled = false
    private(set) var isReachable = false

    @ObservationIgnored private weak var player: PlayerEngine?
    @ObservationIgnored private weak var model: AppModel?
    @ObservationIgnored private var syncTask: Task<Void, Never>?
    @ObservationIgnored private var lastSentTrackId: String?
    @ObservationIgnored private var lastSentArtworkData: Data?
    @ObservationIgnored private var lastSentSignature: String = ""

    func activate(player: PlayerEngine, model: AppModel) {
        self.player = player
        self.model = model
        #if canImport(WatchConnectivity)
        guard WCSession.isSupported() else {
            isSupported = false
            return
        }
        isSupported = true
        let session = WCSession.default
        session.delegate = self
        session.activate()
        refreshSessionFlags(session)

        syncTask?.cancel()
        syncTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                await self.pushNowPlayingIfNeeded(force: false)
                try? await Task.sleep(for: .seconds(2))
            }
        }
        #endif
    }

    func pushNowPlayingIfNeeded(force: Bool = false) async {
        #if canImport(WatchConnectivity)
        guard isSupported, let player else { return }
        let session = WCSession.default
        guard session.activationState == .activated else { return }
        refreshSessionFlags(session)
        guard session.isPaired else { return }

        let current = player.queue.current?.track
        let snap = player.snapshot
        let liked = current.map { model?.likedIDs.contains($0.videoId) ?? player.currentLiked } ?? false

        let signature = "\(current?.videoId ?? "")|\(snap.playing)|\(liked)|\(player.queue.index)|\(player.queue.items.count)"
        if !force && signature == lastSentSignature { return }
        lastSentSignature = signature

        let artworkData: Data?
        if let track = current {
            if track.videoId == lastSentTrackId, let cached = lastSentArtworkData {
                artworkData = cached
            } else {
                let loaded = await loadCompactArtwork(for: track)
                lastSentTrackId = track.videoId
                lastSentArtworkData = loaded
                artworkData = loaded
            }
        } else {
            lastSentTrackId = nil
            lastSentArtworkData = nil
            artworkData = nil
        }

        let payload = buildPayload(player: player, liked: liked, artworkData: artworkData)
        do {
            try session.updateApplicationContext(payload)
        } catch {
            Log.warn("WatchBridge context update failed: \(error.localizedDescription)")
        }
        if session.isReachable {
            session.sendMessage(payload, replyHandler: nil, errorHandler: nil)
        }
        #endif
    }

    private func buildPayload(player: PlayerEngine, liked: Bool, artworkData: Data?) -> [String: Any] {
        let track = player.queue.current?.track
        let snap = player.snapshot
        let upcoming: [[String: Any]] = player.queue.items.enumerated().prefix(12).map { idx, item in
            [
                "index": idx,
                "videoId": item.track.videoId,
                "title": item.track.title,
                "artist": item.track.artist,
                "isCurrent": idx == player.queue.index,
            ]
        }

        var dict: [String: Any] = [
            "type": "state",
            "title": track?.title ?? "Not Playing",
            "artist": track?.artist ?? "",
            "album": track?.album ?? "",
            "videoId": track?.videoId ?? "",
            "isPlaying": snap.playing,
            "isLiked": liked,
            "position": snap.position,
            "duration": snap.duration,
            "queueIndex": player.queue.index,
            "queue": upcoming,
            "updatedAt": Date().timeIntervalSince1970,
        ]
        if let artworkData {
            dict["artwork"] = artworkData
        }
        return dict
    }

    private func loadCompactArtwork(for track: Track) async -> Data? {
        let resolver = AppEnvironment.shared.data.artwork
        let source = resolver.cachedCover(for: track) ?? track.thumbnail
        guard let source, !source.isEmpty else { return nil }
        let url: URL? = if source.hasPrefix("http://") || source.hasPrefix("https://") {
            URL(string: source)
        } else {
            await resolver.url(for: source)
        }
        guard let url, let img = await ImageCache.shared.image(for: url) else { return nil }
        let size = CGSize(width: 140, height: 140)
        let renderer = UIGraphicsImageRenderer(size: size)
        let scaled = renderer.image { _ in
            img.draw(in: CGRect(origin: .zero, size: size))
        }
        return scaled.jpegData(compressionQuality: 0.65)
    }

    private func handleWatchCommand(_ message: [String: Any]) async {
        guard let player else { return }
        guard let cmd = message["command"] as? String else { return }
        switch cmd {
        case "play":
            player.play(from: "watch")
        case "pause":
            player.pause(from: "watch")
        case "toggle":
            player.toggle(from: "watch")
        case "next":
            player.next()
        case "previous":
            player.previous()
        case "like":
            if let track = player.queue.current?.track {
                let currentLiked = model?.likedIDs.contains(track.videoId) ?? player.currentLiked
                let desired = (message["liked"] as? Bool) ?? !currentLiked
                if let model {
                    _ = await model.setLiked(track, liked: desired)
                }
            }
        case "jump":
            if let idx = message["index"] as? Int {
                await player.jump(toIndex: idx)
            }
        case "sync":
            break
        default:
            break
        }
        await pushNowPlayingIfNeeded(force: true)
    }

    #if canImport(WatchConnectivity)
    private func refreshSessionFlags(_ session: WCSession) {
        isPaired = session.isPaired
        isWatchAppInstalled = session.isWatchAppInstalled
        isReachable = session.isReachable
    }
    #endif
}

#if canImport(WatchConnectivity)
extension WatchBridge: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: (any Error)?) {
        Task { @MainActor in
            self.refreshSessionFlags(WCSession.default)
            if activationState == .activated {
                await self.pushNowPlayingIfNeeded(force: true)
            }
        }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {
        Task { @MainActor in self.refreshSessionFlags(WCSession.default) }
    }

    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
        Task { @MainActor in self.refreshSessionFlags(WCSession.default) }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.isReachable
        Task { @MainActor in
            self.refreshSessionFlags(WCSession.default)
            if reachable {
                await self.pushNowPlayingIfNeeded(force: true)
            }
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        nonisolated(unsafe) let copy = message
        Task { @MainActor in
            await self.handleWatchCommand(copy)
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any],
                             replyHandler: @escaping ([String: Any]) -> Void) {
        nonisolated(unsafe) let copy = message
        nonisolated(unsafe) let reply = replyHandler
        Task { @MainActor in
            await self.handleWatchCommand(copy)
            if let player = self.player {
                let liked = player.queue.current.map { self.model?.likedIDs.contains($0.track.videoId) ?? player.currentLiked } ?? false
                let payload = self.buildPayload(player: player, liked: liked, artworkData: self.lastSentArtworkData)
                reply(payload)
            } else {
                reply(["ok": true])
            }
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        nonisolated(unsafe) let copy = userInfo
        Task { @MainActor in
            await self.handleWatchCommand(copy)
        }
    }
}
#endif
#endif
