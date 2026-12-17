import Foundation

// Library, playlists, imports, history, profiles (spec-playback 7, spec-server 1.3/1.4/6/7).

public struct PlaylistSummary: Codable, Hashable, Sendable, Identifiable {
    public var id: Int
    public var name: String
    public var count: Int
    public var updatedAt: Int
    public var thumbnail: String?
    public init(id: Int, name: String, count: Int, updatedAt: Int, thumbnail: String? = nil) {
        self.id = id; self.name = name; self.count = count; self.updatedAt = updatedAt; self.thumbnail = thumbnail
    }
}

public struct Playlist: Codable, Hashable, Sendable, Identifiable {
    public var id: Int
    public var name: String
    public var tracks: [Track]
    public init(id: Int, name: String, tracks: [Track] = []) { self.id = id; self.name = name; self.tracks = tracks }
}

public struct LinkedPlaylist: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var title: String
    public var subtitle: String?
    public var thumbnail: String?
    public var addedAt: Int
    public init(id: String, title: String, subtitle: String? = nil, thumbnail: String? = nil, addedAt: Int = 0) {
        self.id = id; self.title = title; self.subtitle = subtitle; self.thumbnail = thumbnail; self.addedAt = addedAt
    }
}

public struct SpotifyPlaylist: Codable, Hashable, Sendable, Identifiable {
    /// JSON key "source": `embed` (first 100 from Spotify's public page) or `export` (CSV).
    public enum Origin: String, Codable, Sendable { case embed, export }
    public var id: String
    public var name: String
    public var owner: String?
    public var thumbnail: String?
    public var tracks: [Track]
    public var source: Origin
    public var exportAt: Int?
    public var syncedAt: Int
    public var note: String?
    public init(id: String, name: String, owner: String? = nil, thumbnail: String? = nil, tracks: [Track] = [],
                source: Origin = .embed, exportAt: Int? = nil, syncedAt: Int = 0, note: String? = nil) {
        self.id = id; self.name = name; self.owner = owner; self.thumbnail = thumbnail; self.tracks = tracks
        self.source = source; self.exportAt = exportAt; self.syncedAt = syncedAt; self.note = note
    }
}

public struct SpotifySummary: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var owner: String?
    public var thumbnail: String?
    public var count: Int
    public var syncedAt: Int
    public init(id: String, name: String, owner: String? = nil, thumbnail: String? = nil, count: Int = 0, syncedAt: Int = 0) {
        self.id = id; self.name = name; self.owner = owner; self.thumbnail = thumbnail; self.count = count; self.syncedAt = syncedAt
    }
}

public struct LikedEntry: Codable, Hashable, Sendable, Identifiable {
    public enum Status: String, Codable, Sendable, CaseIterable { case matched, unmatched, error, manual, deferred }
    public var id: Int
    /// `local` (heart), `ytmusic`, `lastfm`, `deezer`, `file`, `demus`, … (see `ImportProvider`).
    public var provider: String
    public var title: String
    public var artist: String
    public var album: String?
    public var status: Status
    public var track: Track?
    public init(id: Int, provider: String, title: String, artist: String, album: String? = nil, status: Status, track: Track? = nil) {
        self.id = id; self.provider = provider; self.title = title; self.artist = artist; self.album = album; self.status = status; self.track = track
    }
}

/// Filter of the Library list (`GET /library/liked`). `status == .unmatched` also matches `.error`.
public struct LikedFilter: Hashable, Sendable {
    public var provider: String?
    public var status: LikedEntry.Status?
    public var query: String?
    public init(provider: String? = nil, status: LikedEntry.Status? = nil, query: String? = nil) {
        self.provider = provider; self.status = status; self.query = query
    }
}

/// Known import/library provider tags and their display names (spec-ui 4.3).
public enum ImportProvider {
    public static let local = "local"
    public static let ytmusic = "ytmusic"
    public static let lastfm = "lastfm"
    public static let lastfmSync = "lastfm-sync"
    public static let listenbrainz = "listenbrainz"
    public static let listenbrainzSync = "listenbrainz-sync"
    public static let librefm = "librefm"
    public static let librefmSync = "librefm-sync"
    public static let customScrobble = "custom-scrobble"
    public static let customScrobbleSync = "custom-scrobble-sync"
    public static let spotify = "spotify"
    public static let deezer = "deezer"
    public static let demus = "demus"
    public static let file = "file"
    public static let rematch = "rematch"

    /// Maps a `ScrobbleTargetID` (`lastfm`, `listenbrainz`, `librefm`, `custom`) to its library provider tag.
    public static func forScrobbleTarget(_ targetId: String, twoWay: Bool = false) -> String {
        switch targetId {
        case "lastfm": return twoWay ? lastfmSync : lastfm
        case "listenbrainz": return twoWay ? listenbrainzSync : listenbrainz
        case "librefm": return twoWay ? librefmSync : librefm
        case "custom": return twoWay ? customScrobbleSync : customScrobble
        default: return twoWay ? "\(targetId)-sync" : targetId
        }
    }

    public static func displayName(_ provider: String) -> String {
        switch provider {
        case local: return "Added here"
        case ytmusic: return "YouTube Music"
        case lastfm: return "Last.fm"
        case listenbrainz: return "ListenBrainz"
        case librefm: return "Libre.fm"
        case customScrobble: return "Custom server"
        case spotify: return "Spotify"
        case deezer: return "Deezer"
        case demus: return "Demus"
        case file: return "File"
        case rematch: return "Retry unmatched"
        case lastfmSync: return "Last.fm two-way sync"
        case listenbrainzSync: return "ListenBrainz two-way sync"
        case librefmSync: return "Libre.fm two-way sync"
        case customScrobbleSync: return "Custom server two-way sync"
        default: return provider
        }
    }
}

public struct ImportJob: Codable, Hashable, Sendable, Identifiable {
    public enum Status: String, Codable, Sendable { case running, done, failed }
    public var id: Int
    public var provider: String
    public var status: Status
    public var total: Int
    public var done: Int
    public var matched: Int
    public var error: String?
    public var note: String?
    public var startedAt: Int
    public var finishedAt: Int?
    public init(id: Int, provider: String, status: Status, total: Int = 0, done: Int = 0, matched: Int = 0,
                error: String? = nil, note: String? = nil, startedAt: Int, finishedAt: Int? = nil) {
        self.id = id; self.provider = provider; self.status = status; self.total = total; self.done = done
        self.matched = matched; self.error = error; self.note = note; self.startedAt = startedAt; self.finishedAt = finishedAt
    }
}

/// One parsed import row before matching (spec-server 7).
public struct ImportItem: Codable, Hashable, Sendable {
    public var providerId: String
    public var title: String
    public var artist: String
    public var album: String?
    public var duration: Int?
    public var videoId: String?
    public init(providerId: String, title: String, artist: String, album: String? = nil, duration: Int? = nil, videoId: String? = nil) {
        self.providerId = providerId; self.title = title; self.artist = artist; self.album = album; self.duration = duration; self.videoId = videoId
    }
}

public struct LikedState: Codable, Hashable, Sendable {
    public var inLibrary: Bool
    public var lastfmLoved: Bool?
    public var liked: Bool
    public init(inLibrary: Bool, lastfmLoved: Bool? = nil) {
        self.inLibrary = inLibrary
        self.lastfmLoved = lastfmLoved
        self.liked = inLibrary || lastfmLoved == true
    }
}

public struct HistoryEntry: Codable, Hashable, Sendable {
    public var playedAt: Int
    /// `youtube`, `cache`, `plex`, `jellyfin`, `local`.
    public var source: String
    public var scrobbled: Bool
    public var track: Track
    public init(playedAt: Int, source: String, scrobbled: Bool, track: Track) {
        self.playedAt = playedAt; self.source = source; self.scrobbled = scrobbled; self.track = track
    }
}

public struct ProfileInfo: Codable, Hashable, Sendable {
    public var active: ListenerProfile
    public var freshPlays: Int
    public var freshStartedAt: Int?
    public init(active: ListenerProfile = .main, freshPlays: Int = 0, freshStartedAt: Int? = nil) {
        self.active = active; self.freshPlays = freshPlays; self.freshStartedAt = freshStartedAt
    }
}

/// A scrobble-service similar/top/loved/recent track reference (Last.fm, ListenBrainz, Libre.fm, custom servers).
public struct LastFmTrackRef: Codable, Hashable, Sendable {
    public var artist: String
    public var title: String
    public var match: Double
    public var album: String?
    public var duration: Int?
    public var recordingMBID: String?
    public var recordingMSID: String?
    public init(artist: String, title: String, match: Double = 1, album: String? = nil, duration: Int? = nil,
                recordingMBID: String? = nil, recordingMSID: String? = nil) {
        self.artist = artist; self.title = title; self.match = match
        self.album = album; self.duration = duration
        self.recordingMBID = recordingMBID; self.recordingMSID = recordingMSID
    }
}

/// A remote playlist listed from a scrobbling service (ListenBrainz JSPF playlists & Created-for-you mixes,
/// or smart account playlists like Loved / Top / Recent on Libre.fm, Last.fm, and custom servers).
public struct ScrobbleRemotePlaylist: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var serviceId: String
    public var title: String
    public var creator: String?
    public var subtitle: String?
    public var trackCount: Int?
    public var isCreatedForYou: Bool
    public init(id: String, serviceId: String, title: String, creator: String? = nil, subtitle: String? = nil,
                trackCount: Int? = nil, isCreatedForYou: Bool = false) {
        self.id = id; self.serviceId = serviceId; self.title = title; self.creator = creator
        self.subtitle = subtitle; self.trackCount = trackCount; self.isCreatedForYou = isCreatedForYou
    }
}

/// An imported scrobble-service playlist stored locally (mirrors `SpotifyPlaylist`: tracks resolve on play and
/// can be refreshed with "Sync now").
public struct ScrobblePlaylist: Codable, Hashable, Sendable, Identifiable {
    /// Stable local key (`<serviceId>:<remoteId>`).
    public var id: String
    public var serviceId: String
    public var remoteId: String
    public var name: String
    public var creator: String?
    public var thumbnail: String?
    public var tracks: [Track]
    public var syncedAt: Int
    public init(id: String, serviceId: String, remoteId: String, name: String, creator: String? = nil,
                thumbnail: String? = nil, tracks: [Track] = [], syncedAt: Int = 0) {
        self.id = id; self.serviceId = serviceId; self.remoteId = remoteId; self.name = name
        self.creator = creator; self.thumbnail = thumbnail; self.tracks = tracks; self.syncedAt = syncedAt
    }
}

public struct ScrobblePlaylistSummary: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var serviceId: String
    public var remoteId: String
    public var name: String
    public var creator: String?
    public var thumbnail: String?
    public var count: Int
    public var syncedAt: Int
    public init(id: String, serviceId: String, remoteId: String, name: String, creator: String? = nil,
                thumbnail: String? = nil, count: Int = 0, syncedAt: Int = 0) {
        self.id = id; self.serviceId = serviceId; self.remoteId = remoteId; self.name = name
        self.creator = creator; self.thumbnail = thumbnail; self.count = count; self.syncedAt = syncedAt
    }
}
