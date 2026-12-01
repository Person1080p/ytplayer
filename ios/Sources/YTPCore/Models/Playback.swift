import Foundation

/// InnerTube clients used for audio resolution, in default ladder order (spec-playback 3.2.2).
/// Exact client versions/UAs live in YTPYouTube and must be refreshed from current yt-dlp.
public enum InnerTubeClientKind: String, Codable, Sendable, CaseIterable {
    case androidVR = "ANDROID_VR"
    case ios = "IOS"
    case visionOS = "VISIONOS"
    case iosProducer = "IOS_PRODUCER"
    case tvEmbedded = "TVHTML5_SIMPLY_EMBEDDED_PLAYER"
    case androidMusic = "ANDROID_MUSIC"
    case webRemix = "WEB_REMIX"
}

/// A directly playable YouTube audio stream (spec-playback 3.2).
public struct ResolvedAudio: Codable, Hashable, Sendable {
    public var videoId: String
    /// googlevideo URL (non-ciphered).
    public var url: URL
    /// 140 / 141 / 139 / 18.
    public var itag: Int
    public var mime: String
    public var kbps: Int?
    public var contentLength: Int64?
    public var durationSeconds: Double?
    /// Headers the CDN expects (User-Agent of the client that produced the URL, …). Never cookies.
    public var headers: [String: String]
    /// From the URL `expire=` minus 5 min; fallback now + 4 h.
    public var expiresAt: Date
    public var client: InnerTubeClientKind
    public var isLive: Bool
    public var hlsManifestURL: URL?
    public var title: String?
    public var artist: String?
    public var album: String?
    public var thumbnail: String?
    public var initRange: ClosedRange<Int64>?
    public var indexRange: ClosedRange<Int64>?
    public var loudnessDb: Double?

    public init(videoId: String, url: URL, itag: Int, mime: String, kbps: Int? = nil, contentLength: Int64? = nil,
                durationSeconds: Double? = nil, headers: [String: String] = [:], expiresAt: Date, client: InnerTubeClientKind,
                isLive: Bool = false, hlsManifestURL: URL? = nil, title: String? = nil, artist: String? = nil,
                album: String? = nil, thumbnail: String? = nil, initRange: ClosedRange<Int64>? = nil,
                indexRange: ClosedRange<Int64>? = nil, loudnessDb: Double? = nil) {
        self.videoId = videoId; self.url = url; self.itag = itag; self.mime = mime; self.kbps = kbps
        self.contentLength = contentLength; self.durationSeconds = durationSeconds; self.headers = headers
        self.expiresAt = expiresAt; self.client = client; self.isLive = isLive; self.hlsManifestURL = hlsManifestURL
        self.title = title; self.artist = artist; self.album = album; self.thumbnail = thumbnail
        self.initRange = initRange; self.indexRange = indexRange; self.loudnessDb = loudnessDb
    }
}

/// Options for one resolve call (recovery ladder, spec-playback 1.6 / 3.2.5).
public struct ResolveOptions: Hashable, Sendable {
    /// Start the client ladder after this client (recovery step 1).
    public var startAfter: InnerTubeClientKind?
    /// Ignore cached results.
    public var bypassCache: Bool
    /// Allow escalating to a signed-in client for LOGIN_REQUIRED / age-gated videos.
    public var allowSignedIn: Bool
    public init(startAfter: InnerTubeClientKind? = nil, bypassCache: Bool = false, allowSignedIn: Bool = true) {
        self.startAfter = startAfter; self.bypassCache = bypassCache; self.allowSignedIn = allowSignedIn
    }
    public static let `default` = ResolveOptions()
}

public enum PlaybackPhase: String, Codable, Sendable {
    case idle, loading, paused, playing, stalled, failed
}

/// What the UI shows about the player (web store fields; spec-playback 1.2 / 7).
public struct PlayerSnapshot: Hashable, Sendable {
    public var phase: PlaybackPhase
    /// Intent: true while playing or loading-to-play (the button shows pause with a ring).
    public var playing: Bool
    public var buffering: Bool
    /// Seconds. While a seek is pending this is the seek target (commit 9b385f7).
    public var position: Double
    public var duration: Double
    public var source: AudioSource?
    public var buffered: [ClosedRange<Double>]
    public var streamKbps: Int?
    public var qualityBudget: Int?
    public var netKbps: Int?
    public var currentUID: String?
    public var isLive: Bool

    public init(phase: PlaybackPhase = .idle, playing: Bool = false, buffering: Bool = false, position: Double = 0,
                duration: Double = 0, source: AudioSource? = nil, buffered: [ClosedRange<Double>] = [],
                streamKbps: Int? = nil, qualityBudget: Int? = nil, netKbps: Int? = nil, currentUID: String? = nil,
                isLive: Bool = false) {
        self.phase = phase; self.playing = playing; self.buffering = buffering; self.position = position
        self.duration = duration; self.source = source; self.buffered = buffered; self.streamKbps = streamKbps
        self.qualityBudget = qualityBudget; self.netKbps = netKbps; self.currentUID = currentUID; self.isLive = isLive
    }

    public static let idle = PlayerSnapshot()
}

/// Listening report from the engine to the reporter (spec-server 5.5).
public struct PlaybackEvent: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable { case start, progress, end }
    /// 16 base36 chars, one per play of one track.
    public var sessionId: String
    public var track: Track
    public var event: Kind
    public var position: Double
    public var duration: Double?
    public var source: AudioSource?
    public init(sessionId: String, track: Track, event: Kind, position: Double, duration: Double? = nil, source: AudioSource? = nil) {
        self.sessionId = sessionId; self.track = track; self.event = event; self.position = position
        self.duration = duration; self.source = source
    }
}
