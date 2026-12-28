#if os(iOS)
import AVFoundation
import Foundation
import YTPCore
import YTPPlayback

/// A player item ready for a backend, with what it came from and how to let it go.
@MainActor
final class PreparedItem {
    let uid: String
    let track: Track
    /// The player item. Replaced by a fresh one on the same asset (`itemForInserting`) when this one was attached to a
    /// player before: AVFoundation never lets an item be associated with a player twice (see `ItemAttachPlan`).
    private(set) var item: AVPlayerItem
    let source: PlayableSource
    /// The YouTube video whose cache file backs this item (protected from purge while in use).
    let cacheVideoId: String?
    private let stream: StreamSession?
    private let cache: AudioCacheStore
    private var released = false
    /// The real length when known up front: a YouTube file's `sidx` sum, else the resolver's duration.
    private let knownDuration: Double?
    private var endClamped = false
    /// `item` has been handed to a player (inserted or set as its current item) at least once.
    private(set) var everAttached = false
    /// Fresh items made so far (diagnostics).
    private(set) var renewals = 0

    init(uid: String, track: Track, item: AVPlayerItem, source: PlayableSource, cacheVideoId: String?,
         stream: StreamSession?, cache: AudioCacheStore, knownDuration: Double? = nil) {
        self.uid = uid; self.track = track; self.item = item; self.source = source
        self.cacheVideoId = cacheVideoId; self.stream = stream; self.cache = cache
        self.knownDuration = knownDuration
    }

    /// The real length of a YouTube song: from the stream's index once its head arrived, else what was known up front.
    var realDuration: Double? { stream?.realDuration ?? knownDuration }

    /// The item's duration in seconds (nil while unknown), checked against the real length. The moov fix
    /// (`Mp4HeaderFix`) should already make AVFoundation get it right; if it still reports about twice the real length
    /// (the 2x bug), the real length is reported instead and the item is made to end there (`forwardPlaybackEndTime`),
    /// so the seek bar, Now Playing, crossfade and the gapless advance all follow the real end.
    func checkedDuration() -> Double? {
        if source.isLive { return nil }
        let d = item.duration.seconds
        guard d.isFinite, d > 0 else { return nil }
        guard let real = realDuration, real > 1, d > real * 1.5 else { return d }
        if !endClamped {
            endClamped = true
            item.forwardPlaybackEndTime = CMTime(seconds: real, preferredTimescale: 48_000)
            Log.warn("player: \(cacheVideoId ?? uid) reports \(Int(d)) s for a \(Int(real)) s song; ending it at the real end")
        }
        return real
    }

    /// The item to insert into a player now: `item` itself the first time, else a fresh `AVPlayerItem` on the same
    /// asset (`fresh` forces one, e.g. when the player refuses `item`). The old item is left to its player.
    func itemForInserting(fresh: Bool = false) -> AVPlayerItem {
        if everAttached || fresh {
            let old = item
            let renewed = AVPlayerItem(asset: old.asset)
            renewed.preferredForwardBufferDuration = old.preferredForwardBufferDuration
            renewed.audioMix = old.audioMix
            renewed.audioTimePitchAlgorithm = old.audioTimePitchAlgorithm
            if endClamped { renewed.forwardPlaybackEndTime = old.forwardPlaybackEndTime }
            item = renewed
            renewals += 1
        }
        everAttached = true
        return item
    }

    /// ReplayGain / Sound Check loudness metadata when resolved from YouTube.
    var loudnessDb: Double? {
        if case .youtube(let resolved) = source { return resolved.loudnessDb }
        return nil
    }

    /// Played to the (checked) end.
    var isAtEnd: Bool {
        if source.isLive { return false }
        guard let d = checkedDuration() else { return false }
        let t = item.currentTime().seconds
        return t.isFinite && t >= d - 0.05
    }

    var client: InnerTubeClientKind? {
        if case .youtube(let r) = source { return r.client }
        return nil
    }

    /// The cache entry this item reads, kept out of the purge while it plays or waits as the next item.
    var protectedVideoId: String? { cacheVideoId ?? ItemFactory.protectedVideoId(source) }

    /// Stops the downloader; temporary buffers are deleted (cache parts are kept).
    func release() {
        guard !released else { return }
        released = true
        stream?.invalidate()
        if let id = cacheVideoId {
            let cache = self.cache
            Task { await cache.release(videoId: id) }
        }
    }
}

/// Builds `AVPlayerItem`s for resolved sources (spec-playback 3.3): files directly, Plex/Jellyfin URLs with their
/// headers, livestream HLS directly, YouTube through the caching resource loader (strategy A) or, as the fallback,
/// downloaded completely first (strategy B).
@MainActor
final class ItemFactory {
    let cache: AudioCacheStore
    let resolver: PlaybackSourceResolver
    var onSpeed: (@Sendable (Double) -> Void) = { _ in }

    init(cache: AudioCacheStore, resolver: PlaybackSourceResolver) {
        self.cache = cache
        self.resolver = resolver
    }

    /// Where copies of upcoming picked-folder songs go (`FolderStaging`): the app's caches, readable while locked.
    static let stagingDirectory: URL = (FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        ?? URL(fileURLWithPath: NSTemporaryDirectory())).appendingPathComponent("folder-staging", isDirectory: true)

    /// `stage`: a music-folder file outside the app's container is copied into the app's storage first (the next
    /// song, prepared ahead of the boundary; any load while in the background), so playing it never depends on the
    /// file provider or on data protection while the phone is locked.
    func make(_ source: PlayableSource, track: Track, uid: String, budget: Int?, downloadFirst: Bool,
              stage: Bool = false) async throws -> PreparedItem {
        switch source {
        case .cachedFile(let url, _):
            // Copies saved before the length fix get it now (in place, once; see `Mp4FileRepair`).
            let fix = await Self.repairFile(url)
            return prepared(Self.fileAsset(url), source: source, track: track, uid: uid, cacheVideoId: nil, stream: nil,
                            knownDuration: fix?.duration)
        case .localFile(let url, _):
            var play = url
            let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            if stage, !FolderStaging.isInside(url, container: home) {
                let dir = Self.stagingDirectory
                let started = Date()
                do {
                    play = try await Task.detached(priority: .userInitiated) { try FolderStaging.stage(url, in: dir) }.value
                    PlaybackTrace.record("folder", "staged …/\(url.lastPathComponent) in the app's storage (\(Int(Date().timeIntervalSince(started) * 1000)) ms)")
                } catch {
                    PlaybackTrace.record("folder", "can't stage …/\(url.lastPathComponent): \(YTPError.wrap(error).message)")
                    throw error
                }
            }
            return prepared(AVURLAsset(url: play), source: source, track: track, uid: uid, cacheVideoId: nil, stream: nil)
        case .library(let stream, _):
            let options: [String: Any] = stream.headers.isEmpty ? [:] : ["AVURLAssetHTTPHeaderFieldsKey": stream.headers]
            return prepared(AVURLAsset(url: stream.url, options: options), source: source, track: track, uid: uid,
                            cacheVideoId: nil, stream: nil)
        case .youtube(let r):
            if let hls = r.hlsManifestURL {
                let options: [String: Any] = r.headers.isEmpty ? [:] : ["AVURLAssetHTTPHeaderFieldsKey": r.headers]
                return prepared(AVURLAsset(url: hls, options: options), source: source, track: track, uid: uid, cacheVideoId: nil, stream: nil)
            }
            return try await youtubeItem(r, source: source, track: track, uid: uid, budget: budget, downloadFirst: downloadFirst)
        }
    }

    private func youtubeItem(_ r: ResolvedAudio, source: PlayableSource, track: Track, uid: String, budget: Int?,
                             downloadFirst: Bool) async throws -> PreparedItem {
        let total: Int64
        if let len = r.contentLength, len > 0 {
            total = len
        } else {
            total = try await Self.probeTotal(r)
        }
        // Only the High level (AAC 140/141) becomes a cache copy, as on the server.
        let persist = AudioLevel.forBudget(budget) == .high && (r.itag == 140 || r.itag == 141)
        guard let part = await cache.openPart(videoId: r.videoId, total: total, artist: track.artist.isEmpty ? r.artist : track.artist,
                                              title: track.title.isEmpty ? r.title : track.title, persist: persist)
        else { throw YTPError.unavailable("Couldn't prepare the audio file") }
        if part.isComplete, let done = await cache.finalize(part) {
            let fix = await Self.repairFile(done)
            return prepared(Self.fileAsset(done), source: source, track: track, uid: uid, cacheVideoId: r.videoId, stream: nil,
                            knownDuration: fix?.duration ?? r.durationSeconds)
        }
        let resolver = self.resolver
        let level = AudioLevel.forBudget(budget)
        let videoId = r.videoId
        let stream = StreamSession(resolved: r, part: part, reresolve: { client, switchClient in
            // Mid-song expiry refreshes from the same client; an immediate 403 before any bytes flowed advances past
            // the blocked client right away so we don't burn per-video resolve budget retrying a 403'd client.
            return try await resolver.reresolveYouTube(videoId: videoId, level: level, startAfter: switchClient ? client : nil)
        }, onSpeed: onSpeed)
        if downloadFirst {
            do {
                try await stream.downloadAll()
            } catch {
                stream.invalidate()
                throw error
            }
            stream.invalidate()
            guard let file = await cache.finalize(part) else { throw YTPError.unavailable("Couldn't save the audio file") }
            let fix = await Self.repairFile(file)
            return prepared(Self.fileAsset(file), source: source, track: track, uid: uid, cacheVideoId: r.videoId, stream: nil,
                            knownDuration: fix?.duration ?? r.durationSeconds)
        }
        if r.itag != 18, let hlsURL = await LocalStreamServer.shared.register(stream) {
            stream.startStreaming()
            return prepared(AVURLAsset(url: hlsURL), source: source, track: track, uid: uid, cacheVideoId: r.videoId, stream: stream,
                            knownDuration: r.durationSeconds)
        }
        stream.startStreaming()
        return prepared(stream.makeAsset(), source: source, track: track, uid: uid, cacheVideoId: r.videoId, stream: stream,
                        knownDuration: r.durationSeconds)
    }

    private func prepared(_ asset: AVURLAsset, source: PlayableSource, track: Track, uid: String, cacheVideoId: String?,
                          stream: StreamSession?, knownDuration: Double? = nil) -> PreparedItem {
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 0
        return PreparedItem(uid: uid, track: track, item: item, source: source, cacheVideoId: cacheVideoId, stream: stream, cache: cache,
                            knownDuration: knownDuration)
    }

    /// The video id whose cache copy or stream a source uses (purge protection), nil for folder and library songs.
    nonisolated static func protectedVideoId(_ source: PlayableSource) -> String? {
        switch source {
        case .youtube(let r): return r.videoId
        case .cachedFile(let url, _): return CacheNaming.cachedId(fileName: url.lastPathComponent)
        case .localFile, .library: return nil
        }
    }

    /// The length fix for a finished file (off the main thread; a no-op read for files already fixed or not MP4).
    static func repairFile(_ url: URL) async -> Mp4HeaderFix.Result? {
        await Task.detached(priority: .userInitiated) { Mp4FileRepair.repair(url) }.value
    }

    /// A file asset whose type comes from its bytes when the name says otherwise (an MP3 from the server's cache saved
    /// under another extension would otherwise be opened as MP4, and the reverse).
    static func fileAsset(_ url: URL) -> AVURLAsset {
        let ext = url.pathExtension.lowercased()
        guard let sniffed = sniffAudioMIME(url) else { return AVURLAsset(url: url) }
        let matches = sniffed == "audio/mpeg" ? ext == "mp3" : ["m4a", "mp4", "m4b", "aac"].contains(ext)
        if matches { return AVURLAsset(url: url) }
        return AVURLAsset(url: url, options: [AVURLAssetOverrideMIMETypeKey: sniffed])
    }

    /// `audio/mp4` (an `ftyp` box) or `audio/mpeg` (ID3 tag or an MPEG frame sync) from the first bytes.
    static func sniffAudioMIME(_ url: URL) -> String? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        guard let d = try? h.read(upToCount: 12), d.count >= 4 else { return nil }
        let b = [UInt8](d)
        if b.count >= 8, b[4] == 0x66, b[5] == 0x74, b[6] == 0x79, b[7] == 0x70 { return "audio/mp4" }
        if b[0] == 0x49, b[1] == 0x44, b[2] == 0x33 { return "audio/mpeg" }
        if b[0] == 0xff, b[1] & 0xe0 == 0xe0 { return "audio/mpeg" }
        return nil
    }

    /// `Range: bytes=0-1` → total from `Content-Range` (when the format didn't carry `contentLength`).
    static func probeTotal(_ r: ResolvedAudio) async throws -> Int64 {
        var req = URLRequest(url: r.url)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        for (k, v) in r.headers where k.lowercased() != "cookie" { req.setValue(v, forHTTPHeaderField: k) }
        req.setValue("bytes=0-1", forHTTPHeaderField: "Range")
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        req.timeoutInterval = 15
        let (_, response): (Data, URLResponse)
        do {
            (_, response) = try await URLSession.shared.data(for: req)
        } catch {
            throw YTPError.wrap(error)
        }
        guard let http = response as? HTTPURLResponse else { throw YTPError.network("No response") }
        if http.statusCode == 403 || http.statusCode == 410 { throw YTPError.urlRejected("YouTube refused the audio link") }
        guard http.statusCode == 206, let cr = http.value(forHTTPHeaderField: "Content-Range").flatMap(ByteRanges.contentRange)
        else { throw YTPError.http(status: http.statusCode, message: "YouTube's audio file isn't reachable right now") }
        return cr.total
    }
}
#endif
