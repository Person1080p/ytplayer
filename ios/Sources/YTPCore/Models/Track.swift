import Foundation

// JSON keys are camelCase exactly as the web app and Rust server use them (spec-playback 7),
// so persisted blobs, fixtures and exports stay compatible. Use JSONDecoder default keys.

/// A song or video. `videoId` is the canonical key everywhere (see `MediaID` for the prefixes).
public struct Track: Codable, Hashable, Sendable, Identifiable {
    public var videoId: String
    public var title: String
    public var artist: String
    public var album: String?
    /// Seconds.
    public var duration: Int?
    /// Remote URL, or a pseudo URL (`ytp-plex://…`, `ytp-jf://…`, `ytp-folder://…`) resolved by `ArtworkResolving`.
    public var thumbnail: String?

    public var id: String { videoId }

    public init(videoId: String, title: String, artist: String, album: String? = nil, duration: Int? = nil, thumbnail: String? = nil) {
        self.videoId = videoId
        self.title = title
        self.artist = artist
        self.album = album
        self.duration = duration
        self.thumbnail = thumbnail
    }
}

public struct QueueItem: Codable, Hashable, Sendable, Identifiable {
    /// 12 lowercase hex chars (first 12 of a UUIDv4 without dashes).
    public var uid: String
    public var track: Track
    /// Added by autoplay / radio.
    public var auto: Bool

    public var id: String { uid }

    public init(uid: String, track: Track, auto: Bool = false) {
        self.uid = uid
        self.track = track
        self.auto = auto
    }
}

public enum InsertAt: String, Codable, Sendable, CaseIterable {
    case next, end, now
}

/// Native-only (not in the web app): exposed through CarPlay / remote commands. Persisted with the queue.
public enum RepeatMode: String, Codable, Sendable, CaseIterable {
    case off, all, one
}

public enum ListenerProfile: String, Codable, Sendable, CaseIterable {
    case main, fresh
}

/// The play queue of one listener profile. Pure value; mutations live in YTPData (`Queue+Mutations`).
public struct Queue: Codable, Hashable, Sendable {
    public var items: [QueueItem]
    public var index: Int
    public var autoplay: Bool
    /// Bumped on every save. Consumers ignore a queue whose version is older than the one they hold.
    public var version: Int
    public var profile: ListenerProfile
    public var repeatMode: RepeatMode

    public init(items: [QueueItem] = [], index: Int = 0, autoplay: Bool = true, version: Int = 0,
                profile: ListenerProfile = .main, repeatMode: RepeatMode = .off) {
        self.items = items
        self.index = index
        self.autoplay = autoplay
        self.version = version
        self.profile = profile
        self.repeatMode = repeatMode
    }

    public var current: QueueItem? { items.indices.contains(index) ? items[index] : nil }
    public var nextItem: QueueItem? { items.indices.contains(index + 1) ? items[index + 1] : nil }
    public var remaining: Int { max(0, items.count - (index + 1)) }

    enum CodingKeys: String, CodingKey { case items, index, autoplay, version, profile, repeatMode }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        items = try c.decodeIfPresent([QueueItem].self, forKey: .items) ?? []
        index = try c.decodeIfPresent(Int.self, forKey: .index) ?? 0
        autoplay = try c.decodeIfPresent(Bool.self, forKey: .autoplay) ?? true
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 0
        profile = (try? c.decodeIfPresent(ListenerProfile.self, forKey: .profile)) ?? .main
        repeatMode = (try? c.decodeIfPresent(RepeatMode.self, forKey: .repeatMode)) ?? .off
    }
}
