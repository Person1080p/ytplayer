import Foundation

// YouTube Music browse/search models (spec-server 1, spec-playback 7).

public struct HomeItem: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable { case song, video, playlist, album, artist }
    public var kind: Kind
    public var title: String
    public var subtitle: String
    public var thumbnail: String?
    public var videoId: String?
    public var playlistId: String?
    public var browseId: String?
    public var track: Track?

    public init(kind: Kind, title: String, subtitle: String = "", thumbnail: String? = nil, videoId: String? = nil,
                playlistId: String? = nil, browseId: String? = nil, track: Track? = nil) {
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
        self.thumbnail = thumbnail
        self.videoId = videoId
        self.playlistId = playlistId
        self.browseId = browseId
        self.track = track
    }

    /// A song HomeItem wrapping a track (used by library shelves and the folder shelf).
    public static func song(_ t: Track) -> HomeItem {
        HomeItem(kind: .song, title: t.title, subtitle: t.artist, thumbnail: t.thumbnail, videoId: t.videoId, track: t)
    }
}

public struct Shelf: Codable, Hashable, Sendable {
    public var title: String
    public var items: [HomeItem]
    /// List-style shelf (YouTube's "Quick picks" / "Song mixes", `numItemsPerColumn`): songs in a paged grid with this many rows.
    public var rows: Int?
    public init(title: String, items: [HomeItem], rows: Int? = nil) { self.title = title; self.items = items; self.rows = rows }
}

public struct HomeFeed: Codable, Hashable, Sendable {
    public var shelves: [Shelf]
    /// Opaque `"<visitorData>|<token>"`; nil = end of feed.
    public var continuation: String?
    public init(shelves: [Shelf] = [], continuation: String? = nil) { self.shelves = shelves; self.continuation = continuation }
}

public struct TrackPage: Codable, Hashable, Sendable {
    public var tracks: [Track]
    public var continuation: String?
    public init(tracks: [Track] = [], continuation: String? = nil) { self.tracks = tracks; self.continuation = continuation }
}

public struct BrowseRef: Codable, Hashable, Sendable {
    public var browseId: String
    public var params: String?
    public init(browseId: String, params: String? = nil) { self.browseId = browseId; self.params = params }
}

public struct ArtistShelf: Codable, Hashable, Sendable {
    public var title: String
    public var items: [HomeItem]
    public var more: BrowseRef?
    public init(title: String, items: [HomeItem], more: BrowseRef? = nil) { self.title = title; self.items = items; self.more = more }
}

public struct ArtistPage: Codable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var thumbnail: String?
    public var description: String?
    public var stats: String?
    public var radioPlaylistId: String?
    public var topSongs: [Track]
    public var songsPlaylistId: String?
    public var shelves: [ArtistShelf]

    public init(id: String, name: String, thumbnail: String? = nil, description: String? = nil, stats: String? = nil,
                radioPlaylistId: String? = nil, topSongs: [Track] = [], songsPlaylistId: String? = nil, shelves: [ArtistShelf] = []) {
        self.id = id
        self.name = name
        self.thumbnail = thumbnail
        self.description = description
        self.stats = stats
        self.radioPlaylistId = radioPlaylistId
        self.topSongs = topSongs
        self.songsPlaylistId = songsPlaylistId
        self.shelves = shelves
    }
}

public struct GridPage: Codable, Hashable, Sendable {
    public var title: String
    public var items: [HomeItem]
    public init(title: String = "", items: [HomeItem] = []) { self.title = title; self.items = items }
}

/// Playlist/album/podcast header (`playlist_info`).
public struct HeaderInfo: Codable, Hashable, Sendable {
    public var title: String?
    public var artist: String?
    public var thumbnail: String?
    public init(title: String? = nil, artist: String? = nil, thumbnail: String? = nil) { self.title = title; self.artist = artist; self.thumbnail = thumbnail }
}

public enum SearchFilter: String, Codable, Sendable, CaseIterable { case songs, artists, albums }

public struct SearchResults: Codable, Hashable, Sendable {
    public var top: HomeItem?
    public var songs: [Track]
    public var artists: [HomeItem]
    public var albums: [HomeItem]
    public var playlists: [HomeItem]
    public var videos: [Track]
    /// Set when YouTube search failed and these are library / audio-cache results.
    public var fallback: String?

    public init(top: HomeItem? = nil, songs: [Track] = [], artists: [HomeItem] = [], albums: [HomeItem] = [],
                playlists: [HomeItem] = [], videos: [Track] = [], fallback: String? = nil) {
        self.top = top
        self.songs = songs
        self.artists = artists
        self.albums = albums
        self.playlists = playlists
        self.videos = videos
        self.fallback = fallback
    }

    public static let empty = SearchResults()
}
