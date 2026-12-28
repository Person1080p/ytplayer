#if os(iOS)
import Foundation
import YTPCore
import YTPYouTube

/// `YouTubeStreamResolver` backed by yt-dlp running in the embedded Python (`YtDlpEngine`).
///
/// - Clients: VISIONOS then IOS_PRODUCER, the same JS-free clients as the InnerTube ladder (no JS runtime on iOS).
/// - Format per level, mirroring `FormatPicker`: high = `bestaudio[ext=m4a]/140/141`, medium/low prefer 139 only
///   when HE-AAC is allowed. itag 18 (muxed mp4) is the last resort, as in the ladder.
/// - `gate` is the InnerTube resolver's `RateGate`, shared: a 429 / "try again later" seen by yt-dlp pauses both
///   resolvers (so the fallback doesn't hit YouTube right after a block); a bot check doesn't trip it.
/// - Results are cached (`videoId|level|ytdlp`) until the URL's expiry, with single-flight, like the ladder.
/// - Anonymous: the Google sign-in cookies are never passed to yt-dlp (the InnerTube resolver doesn't send them for
///   audio either). yt-dlp keeps its own visitor cookies in Application Support.
/// - Errors map onto the same `YTPError` classes as `PlayabilityClassifier` (bot check / 429 → `.rateLimited`,
///   gone → `.videoGone`, age gate → `.loginRequired`, offline → `.network`, else `.unavailable`).
final class YtDlpStreamResolver: YouTubeStreamResolver, Sendable {
    let engine: YtDlpEngine
    let settings: any KeyValueStore
    let clock: any Clock
    let cache: ResolveCache
    let gate: RateGate?

    init(engine: YtDlpEngine = .shared, settings: any KeyValueStore, clock: any Clock = SystemClock(), gate: RateGate? = nil) {
        self.engine = engine
        self.settings = settings
        self.clock = clock
        self.gate = gate
        self.cache = ResolveCache(clock: clock)
    }

    func resolve(videoId: String, level: AudioLevel, options: ResolveOptions) async throws -> ResolvedAudio {
        guard MediaID.isYouTubeId(videoId) else { throw YTPError.badRequest("not a YouTube video id: \(videoId)") }
        let key = "\(videoId)|\(level.rawValue)|ytdlp"
        if !options.bypassCache, let hit = await cache.get(key) { return hit }
        try await gate?.check()
        let format = Self.format(for: level, allowHEAAC: settings.bool(SettingsKey.deviceAllowHEAAC) ?? false)
        let resolved = try await cache.flight(key) { [engine, clock, gate] in
            try Task.checkCancellation()
            let v: JSONValue
            do {
                v = try await engine.resolve(videoId: videoId, format: format, fresh: false)
            } catch let e as PythonRuntime.LoadError {
                throw YTPError.unavailable("yt-dlp isn't available: \(e.description)")
            }
            if Self.isHardRateLimit(v) { await gate?.tripped() }
            let r = try Self.map(v, videoId: videoId, now: clock.now())
            await gate?.succeeded()
            return r
        }
        await cache.put(key, resolved)
        return resolved
    }

    func invalidate(videoId: String) async {
        await cache.invalidate(videoId: videoId)
    }

    // MARK: Mapping

    static func format(for level: AudioLevel, allowHEAAC: Bool) -> String {
        switch level {
        case .high: return "bestaudio[ext=m4a]/140/141/234/233/18/bestaudio/best"
        case .medium, .low:
            return allowHEAAC
                ? "139/140/bestaudio[ext=m4a]/233/234/18/bestaudio/best"
                : "140/bestaudio[ext=m4a]/234/233/139/18/bestaudio/best"
        }
    }

    static func clientKind(_ name: String?) -> InnerTubeClientKind {
        switch name?.lowercased() {
        case "ios_producer": return .iosProducer
        case "visionos": return .visionOS
        case "android_vr": return .androidVR
        case "ios": return .ios
        case "tv_embedded", "tv_simply", "web_embedded": return .tvEmbedded
        case "web_music": return .webRemix
        default: return .iosProducer
        }
    }

    static func map(_ v: JSONValue, videoId: String, now: Date) throws -> ResolvedAudio {
        guard v["ok"]?.boolValue == true else { throw error(v) }
        guard let s = v["url"]?.stringValue, let url = URL(string: s) else {
            throw YTPError.unavailable("yt-dlp returned no audio URL")
        }
        var headers: [String: String] = [:]
        for (k, value) in v["headers"]?.objectValue ?? [:] {
            if let str = value.stringValue { headers[k] = str }
        }
        let isLive = v["is_live"]?.boolValue ?? false
        let isHLS = isLive || (v["is_hls"]?.boolValue ?? false) || url.pathExtension.lowercased() == "m3u8"
        let filesize = isHLS ? nil : v["filesize"]?.doubleValue.map { Int64($0) }
        return ResolvedAudio(
            videoId: videoId, url: url, itag: v["itag"]?.intValue ?? 0,
            mime: isHLS ? "application/vnd.apple.mpegurl" : (v["mime"]?.stringValue ?? "audio/mp4"),
            kbps: v["abr"]?.doubleValue.map { Int($0.rounded()) }, contentLength: filesize,
            durationSeconds: isLive ? nil : v["duration"]?.doubleValue, headers: headers,
            expiresAt: InnerTubeStreamResolver.expiry(of: url, now: now),
            client: clientKind(v["client"]?.stringValue), isLive: isLive, hlsManifestURL: isHLS ? url : nil,
            title: v["title"]?.stringValue, artist: v["artist"]?.stringValue, album: v["album"]?.stringValue,
            thumbnail: v["thumbnail"]?.stringValue)
    }

    /// Driver failure → the app's error classes. The message wording follows `PlayabilityClassifier`.
    static func error(_ v: JSONValue) -> YTPError {
        let message = v["error"]?.stringValue ?? "yt-dlp couldn't resolve this song"
        let kind = v["kind"]?.stringValue ?? "other"
        let m = message.lowercased()
        if kind == "load" { return .unavailable("yt-dlp isn't available: \(message)") }
        // yt-dlp's "Sign in to confirm your age" would otherwise read as a bot check.
        if m.contains("confirm your age") || m.contains("age-restricted") || m.contains("age restricted")
            || m.contains("inappropriate for some users") {
            return .loginRequired(PlayabilityClassifier.ageRestrictedMessage)
        }
        if kind == "bot" || kind == "rate" || PlayabilityClassifier.isRateLimited(message) {
            return .rateLimited(PlayabilityClassifier.rateLimitedMessage)
        }
        if kind == "formats" || kind == "not_live" {
            return .unavailable(message)
        }
        if kind == "gone" || PlayabilityClassifier.isVideoGone(message) {
            return .videoGone(PlayabilityClassifier.videoGoneMessage)
        }
        if kind == "login" { return .loginRequired(message) }
        if kind == "network" { return .network(message) }
        return .unavailable(message)
    }

    /// True for a yt-dlp failure that came from YouTube answering 429 / "try again later" (not a bot check):
    /// the composite resolver doesn't hammer YouTube again with the fallback after one of these.
    static func isHardRateLimit(_ v: JSONValue) -> Bool { v["kind"]?.stringValue == "rate" }
}
#endif
