import Foundation

// Audio sources, library matches, Plex/Jellyfin connection models (spec-playback 7, spec-server 8).

/// Where the audio that plays now comes from (the source badge).
public enum AudioSource: String, Codable, Sendable, CaseIterable {
    case plex, jellyfin, local, cache, youtube

    /// Badge label (spec-ui 3.7).
    public var label: String {
        switch self {
        case .plex: return "Plex"
        case .jellyfin: return "Jellyfin"
        case .local: return "Music folder"
        case .cache: return "Cached"
        case .youtube: return "YouTube"
        }
    }
}

/// The four user-orderable sources. `allCases` is the default order (all on).
public enum SourceId: String, Codable, Sendable, CaseIterable {
    case plex, jellyfin, local, youtube

    /// Label used in "Not found in A, B or C".
    public var notFoundLabel: String {
        switch self {
        case .plex: return "Plex"
        case .jellyfin: return "Jellyfin"
        case .local: return "the music folder"
        case .youtube: return "YouTube"
        }
    }

    public var displayName: String {
        switch self {
        case .plex: return "Plex"
        case .jellyfin: return "Jellyfin"
        case .local: return "Music folder"
        case .youtube: return "YouTube"
        }
    }
}

public enum LibrarySourceId: String, Codable, Sendable, CaseIterable {
    case plex, jellyfin, local

    public var sourceId: SourceId {
        switch self {
        case .plex: return .plex
        case .jellyfin: return .jellyfin
        case .local: return .local
        }
    }

    public var audioSource: AudioSource {
        switch self {
        case .plex: return .plex
        case .jellyfin: return .jellyfin
        case .local: return .local
        }
    }

    /// Tab label in the audio source sheet ("Plex", "Jellyfin", "Folder").
    public var tabLabel: String {
        switch self {
        case .plex: return "Plex"
        case .jellyfin: return "Jellyfin"
        case .local: return "Folder"
        }
    }
}

public struct SourcePref: Codable, Hashable, Sendable {
    public var id: SourceId
    public var on: Bool
    public init(id: SourceId, on: Bool = true) { self.id = id; self.on = on }

    public static let defaults: [SourcePref] = SourceId.allCases.map { SourcePref(id: $0, on: true) }
}

/// A playable item in a library (Plex track, Jellyfin item, music-folder file).
public struct LibraryItem: Codable, Hashable, Sendable {
    public var source: LibrarySourceId
    /// Plex ratingKey / Jellyfin 32-hex item id / folder id without the `local_` prefix.
    public var itemId: String
    public var title: String
    public var artist: String
    public var albumArtist: String?
    public var album: String?
    public var duration: Int?
    /// Lowercased codec or container (`mp3`, `flac`, `aac`, …), nil when unknown.
    public var codec: String?
    /// Plex `Media[0].Part[0].key`.
    public var partKey: String?
    /// Folder: path relative to the picked folder root.
    public var relativePath: String?
    public var thumbnail: String?

    public init(source: LibrarySourceId, itemId: String, title: String, artist: String, albumArtist: String? = nil,
                album: String? = nil, duration: Int? = nil, codec: String? = nil, partKey: String? = nil,
                relativePath: String? = nil, thumbnail: String? = nil) {
        self.source = source; self.itemId = itemId; self.title = title; self.artist = artist; self.albumArtist = albumArtist
        self.album = album; self.duration = duration; self.codec = codec; self.partKey = partKey
        self.relativePath = relativePath; self.thumbnail = thumbnail
    }

    /// The `Track` id of this item (`plex_…`, `jf_…`, `local_…`).
    public var videoId: String {
        switch source {
        case .plex: return MediaID.plexPrefix + itemId
        case .jellyfin: return MediaID.jellyfinPrefix + itemId
        case .local: return MediaID.localPrefix + itemId
        }
    }

    public var track: Track {
        Track(videoId: videoId, title: title, artist: artist, album: album, duration: duration, thumbnail: thumbnail)
    }
}

/// How to play a library item.
public struct LibraryStream: Hashable, Sendable {
    public var url: URL
    public var kbps: Int?
    /// Transcoded streams (MP3 without length) usually can't seek.
    public var isTranscode: Bool
    public var headers: [String: String]
    public init(url: URL, kbps: Int? = nil, isTranscode: Bool = false, headers: [String: String] = [:]) {
        self.url = url; self.kbps = kbps; self.isTranscode = isTranscode; self.headers = headers
    }
}

public struct SourceInfo: Codable, Hashable, Sendable {
    public struct Item: Codable, Hashable, Sendable {
        public var source: LibrarySourceId
        public var itemId: String
        public var title: String
        public var artist: String
        public init(source: LibrarySourceId, itemId: String, title: String, artist: String) {
            self.source = source; self.itemId = itemId; self.title = title; self.artist = artist
        }
    }
    public var source: AudioSource
    public var kbps: Int?
    public var item: Item?
    public init(source: AudioSource, kbps: Int? = nil, item: Item? = nil) { self.source = source; self.kbps = kbps; self.item = item }
}

/// State of a song's match in one library (the audio source sheet's library tabs).
public struct LibraryChoice: Codable, Hashable, Sendable {
    public enum Mode: String, Codable, Sendable { case auto, picked, off }
    public struct Candidate: Codable, Hashable, Sendable {
        public var track: Track
        public var score: Double
        public var live: Bool
        public init(track: Track, score: Double, live: Bool) { self.track = track; self.score = score; self.live = live }
    }
    public var mode: Mode
    /// Item id (Plex ratingKey / Jellyfin item id / folder id sans `local_`).
    public var current: String?
    public var candidates: [Candidate]
    public init(mode: Mode = .auto, current: String? = nil, candidates: [Candidate] = []) {
        self.mode = mode; self.current = current; self.candidates = candidates
    }
}

public struct YoutubeMatch: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case selfVideo = "self", picked, matched, none, unknown, plex, library
    }
    public var kind: Kind
    public var track: Track?
    public var missing: Bool
    public init(kind: Kind, track: Track? = nil, missing: Bool = false) { self.kind = kind; self.track = track; self.missing = missing }
}

public struct PlexServer: Codable, Hashable, Sendable {
    public struct Connection: Codable, Hashable, Sendable {
        public var uri: String
        public var local: Bool
        public var relay: Bool
        public init(uri: String, local: Bool, relay: Bool) { self.uri = uri; self.local = local; self.relay = relay }
    }
    public var name: String
    public var clientIdentifier: String
    public var accessToken: String
    public var owned: Bool
    public var connections: [Connection]
    public init(name: String, clientIdentifier: String, accessToken: String, owned: Bool, connections: [Connection]) {
        self.name = name; self.clientIdentifier = clientIdentifier; self.accessToken = accessToken; self.owned = owned; self.connections = connections
    }
}

public struct PlexPin: Codable, Hashable, Sendable {
    public var id: Int
    public var code: String
    public var authUrl: String
    public init(id: Int, code: String, authUrl: String) { self.id = id; self.code = code; self.authUrl = authUrl }
}

public struct PlexInfo: Codable, Hashable, Sendable {
    public var connected: Bool
    public var url: String?
    public var loggedIn: Bool
    public init(connected: Bool = false, url: String? = nil, loggedIn: Bool = false) { self.connected = connected; self.url = url; self.loggedIn = loggedIn }
}

public struct JellyfinInfo: Codable, Hashable, Sendable {
    public var connected: Bool
    public var url: String?
    public var serverName: String?
    public var user: String?
    public init(connected: Bool = false, url: String? = nil, serverName: String? = nil, user: String? = nil) {
        self.connected = connected; self.url = url; self.serverName = serverName; self.user = user
    }
}

public struct LastFmInfo: Codable, Hashable, Sendable {
    /// API key + secret present.
    public var configured: Bool
    public var connected: Bool
    public var username: String?
    public init(configured: Bool = false, connected: Bool = false, username: String? = nil) {
        self.configured = configured; self.connected = connected; self.username = username
    }
}
