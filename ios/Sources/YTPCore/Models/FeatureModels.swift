import Foundation

// MARK: - Playback & Audio Models

public enum EQPreset: String, Codable, Hashable, Sendable, CaseIterable, Identifiable {
    case flat
    case bassBoost = "bass_boost"
    case vocalClarity = "vocal_clarity"
    case electronic
    case rock
    case acoustic
    case trebleBoost = "treble_boost"
    case lateNight = "late_night"
    case custom

    public var id: String { rawValue }

    /// 6-band center frequencies in Hz.
    public static let frequencies: [Double] = [60, 230, 910, 3600, 7500, 14000]
    public static let frequencyLabels: [String] = ["60", "230", "910", "3.6k", "7.5k", "14k"]

    public var displayName: String {
        switch self {
        case .flat: return "Flat"
        case .bassBoost: return "Bass Boost"
        case .vocalClarity: return "Vocal Clarity"
        case .electronic: return "Electronic"
        case .rock: return "Rock"
        case .acoustic: return "Acoustic"
        case .trebleBoost: return "Treble Boost"
        case .lateNight: return "Late Night"
        case .custom: return "Custom"
        }
    }

    public var defaultBands: [Double] {
        switch self {
        case .flat:         return [0, 0, 0, 0, 0, 0]
        case .bassBoost:    return [6, 4.5, 1, 0, 0.5, 0]
        case .vocalClarity: return [-2, -1, 3.5, 4.5, 2, 0]
        case .electronic:   return [5, 3, -1, 2, 4, 4.5]
        case .rock:         return [4, 2, -1.5, 2.5, 4, 3]
        case .acoustic:     return [2.5, 1.5, 1, 2, 3, 2]
        case .trebleBoost:  return [-1, 0, 1, 3.5, 5, 6]
        case .lateNight:    return [3, 2, 0.5, 1, -1.5, -3]
        case .custom:       return [0, 0, 0, 0, 0, 0]
        }
    }

    public static func clampedBands(_ bands: [Double]) -> [Double] {
        var out = bands.prefix(frequencies.count).map { min(12, max(-12, $0)) }
        while out.count < frequencies.count { out.append(0) }
        return out
    }
}

public enum SleepTimerMode: Equatable, Hashable, Sendable {
    case off
    case countdown(endDate: Date)
    case endOfTrack

    public var isActive: Bool { self != .off }
}

// MARK: - Offline & Downloads Models

public enum DownloadState: Equatable, Hashable, Sendable {
    case notDownloaded
    case queued
    case downloading(progress: Double)
    case downloaded
    case failed(String)

    public var isDownloaded: Bool {
        if case .downloaded = self { return true }
        return false
    }

    public var isActive: Bool {
        switch self {
        case .queued, .downloading: return true
        default: return false
        }
    }
}

public struct CollectionDownloadProgress: Equatable, Hashable, Sendable {
    public var total: Int
    public var completed: Int
    public var active: Int
    public var failed: Int

    public init(total: Int = 0, completed: Int = 0, active: Int = 0, failed: Int = 0) {
        self.total = total; self.completed = completed; self.active = active; self.failed = failed
    }

    public var fraction: Double { total > 0 ? Double(completed) / Double(total) : 0 }
    public var isComplete: Bool { total > 0 && completed >= total }
    public var isDownloading: Bool { active > 0 }
}

// MARK: - Library & Playlist Management Models

public enum LibraryBrowseMode: String, Codable, Hashable, Sendable, CaseIterable, Identifiable {
    case songs, artists, albums, downloaded
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .songs: return "Songs"
        case .artists: return "Artists"
        case .albums: return "Albums"
        case .downloaded: return "Downloaded"
        }
    }
}

public enum TrackSortOrder: String, Codable, Hashable, Sendable, CaseIterable, Identifiable {
    case dateAdded = "date_added"
    case title
    case artist
    case duration

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .dateAdded: return "Date Added"
        case .title: return "Title"
        case .artist: return "Artist"
        case .duration: return "Duration"
        }
    }
}

public struct PlaylistFolder: Codable, Hashable, Sendable, Identifiable {
    public var id: Int
    public var name: String
    public var sortOrder: Int
    public var createdAt: Int

    public init(id: Int, name: String, sortOrder: Int = 0, createdAt: Int = 0) {
        self.id = id; self.name = name; self.sortOrder = sortOrder; self.createdAt = createdAt
    }
}

public struct PlaylistMeta: Codable, Hashable, Sendable {
    public var playlistId: Int
    public var description: String?
    public var customCoverPath: String?
    public var folderId: Int?
    public var pinned: Bool
    public var pinnedAt: Int

    public init(playlistId: Int, description: String? = nil, customCoverPath: String? = nil,
                folderId: Int? = nil, pinned: Bool = false, pinnedAt: Int = 0) {
        self.playlistId = playlistId; self.description = description; self.customCoverPath = customCoverPath
        self.folderId = folderId; self.pinned = pinned; self.pinnedAt = pinnedAt
    }
}

public struct PinnedItem: Codable, Hashable, Sendable, Identifiable {
    public enum Kind: String, Codable, Hashable, Sendable {
        case playlist, album, artist, linkedPlaylist, spotifyPlaylist, scrobblePlaylist
    }
    public var kind: Kind
    public var itemId: String
    public var title: String
    public var subtitle: String?
    public var thumbnail: String?
    public var pinnedAt: Int

    public var id: String { "\(kind.rawValue):\(itemId)" }

    public init(kind: Kind, itemId: String, title: String, subtitle: String? = nil,
                thumbnail: String? = nil, pinnedAt: Int = 0) {
        self.kind = kind; self.itemId = itemId; self.title = title
        self.subtitle = subtitle; self.thumbnail = thumbnail; self.pinnedAt = pinnedAt
    }
}

public struct TrackFileInfo: Hashable, Sendable {
    public var track: Track
    public var sourceLabel: String
    public var codec: String?
    public var bitrateKbps: Int?
    public var fileSizeBytes: Int64?
    public var filePath: String?
    public var isCached: Bool
    public var isExplicitlyDownloaded: Bool
    public var loudnessDb: Double?
    public var playCount: Int
    public var lastPlayedAt: Int?
    public var inLibrary: Bool

    public init(track: Track, sourceLabel: String = "YouTube", codec: String? = nil, bitrateKbps: Int? = nil,
                fileSizeBytes: Int64? = nil, filePath: String? = nil, isCached: Bool = false,
                isExplicitlyDownloaded: Bool = false, loudnessDb: Double? = nil, playCount: Int = 0,
                lastPlayedAt: Int? = nil, inLibrary: Bool = false) {
        self.track = track; self.sourceLabel = sourceLabel; self.codec = codec; self.bitrateKbps = bitrateKbps
        self.fileSizeBytes = fileSizeBytes; self.filePath = filePath; self.isCached = isCached
        self.isExplicitlyDownloaded = isExplicitlyDownloaded; self.loudnessDb = loudnessDb
        self.playCount = playCount; self.lastPlayedAt = lastPlayedAt; self.inLibrary = inLibrary
    }
}

// MARK: - Discovery, Search & Stats Models

public enum StatsPeriod: String, Codable, Hashable, Sendable, CaseIterable, Identifiable {
    case week, month, year, allTime = "all_time"

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .week: return "This Week"
        case .month: return "This Month"
        case .year: return "This Year"
        case .allTime: return "All Time"
        }
    }

    public var windowSeconds: Int? {
        switch self {
        case .week: return 7 * 86_400
        case .month: return 30 * 86_400
        case .year: return 365 * 86_400
        case .allTime: return nil
        }
    }
}

public struct TopTrackStat: Hashable, Sendable, Identifiable {
    public var track: Track
    public var plays: Int
    public var totalSeconds: Int
    public var id: String { track.videoId }

    public init(track: Track, plays: Int, totalSeconds: Int) {
        self.track = track; self.plays = plays; self.totalSeconds = totalSeconds
    }
}

public struct TopArtistStat: Hashable, Sendable, Identifiable {
    public var artist: String
    public var plays: Int
    public var totalSeconds: Int
    public var thumbnail: String?
    public var topTrackTitle: String?
    public var id: String { artist.lowercased() }

    public init(artist: String, plays: Int, totalSeconds: Int, thumbnail: String? = nil, topTrackTitle: String? = nil) {
        self.artist = artist; self.plays = plays; self.totalSeconds = totalSeconds
        self.thumbnail = thumbnail; self.topTrackTitle = topTrackTitle
    }
}

public struct DailyListeningStat: Hashable, Sendable, Identifiable {
    public var dayKey: String   // yyyy-MM-dd
    public var plays: Int
    public var seconds: Int
    public var id: String { dayKey }

    public init(dayKey: String, plays: Int, seconds: Int) {
        self.dayKey = dayKey; self.plays = plays; self.seconds = seconds
    }
}

public struct ListeningStats: Hashable, Sendable {
    public var period: StatsPeriod
    public var totalPlays: Int
    public var totalSeconds: Int
    public var uniqueTracks: Int
    public var uniqueArtists: Int
    public var streakDays: Int
    public var topTracks: [TopTrackStat]
    public var topArtists: [TopArtistStat]
    public var daily: [DailyListeningStat]
    public var peakHour: Int?

    public init(period: StatsPeriod = .month, totalPlays: Int = 0, totalSeconds: Int = 0,
                uniqueTracks: Int = 0, uniqueArtists: Int = 0, streakDays: Int = 0,
                topTracks: [TopTrackStat] = [], topArtists: [TopArtistStat] = [],
                daily: [DailyListeningStat] = [], peakHour: Int? = nil) {
        self.period = period; self.totalPlays = totalPlays; self.totalSeconds = totalSeconds
        self.uniqueTracks = uniqueTracks; self.uniqueArtists = uniqueArtists; self.streakDays = streakDays
        self.topTracks = topTracks; self.topArtists = topArtists; self.daily = daily; self.peakHour = peakHour
    }

    public var totalMinutes: Int { totalSeconds / 60 }
}

public struct SearchHistoryEntry: Codable, Hashable, Sendable, Identifiable {
    public var query: String
    public var searchedAt: Int
    public var id: String { query.lowercased() }

    public init(query: String, searchedAt: Int) {
        self.query = query; self.searchedAt = searchedAt
    }
}

public struct ContentFilterRule: Codable, Hashable, Sendable, Identifiable {
    public enum Kind: String, Codable, Hashable, Sendable {
        case hiddenTrack = "hidden_track"
        case dislikedTrack = "disliked_track"
        case blockedArtist = "blocked_artist"
    }
    public var kind: Kind
    public var key: String
    public var label: String
    public var createdAt: Int
    public var id: String { "\(kind.rawValue):\(key)" }

    public init(kind: Kind, key: String, label: String, createdAt: Int) {
        self.kind = kind; self.key = key; self.label = label; self.createdAt = createdAt
    }
}

public struct FollowedArtist: Codable, Hashable, Sendable, Identifiable {
    public var artistKey: String
    public var artistId: String?
    public var name: String
    public var thumbnail: String?
    public var followedAt: Int
    public var lastCheckedAt: Int
    public var id: String { artistKey }

    public init(artistKey: String, artistId: String? = nil, name: String, thumbnail: String? = nil,
                followedAt: Int = 0, lastCheckedAt: Int = 0) {
        self.artistKey = artistKey; self.artistId = artistId; self.name = name
        self.thumbnail = thumbnail; self.followedAt = followedAt; self.lastCheckedAt = lastCheckedAt
    }
}

public struct NewReleaseItem: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var title: String
    public var artistName: String
    public var artistId: String?
    public var kind: String    // "album", "single", "song"
    public var thumbnail: String?
    public var year: String?
    public var discoveredAt: Int
    public var seen: Bool

    public init(id: String, title: String, artistName: String, artistId: String? = nil, kind: String = "album",
                thumbnail: String? = nil, year: String? = nil, discoveredAt: Int = 0, seen: Bool = false) {
        self.id = id; self.title = title; self.artistName = artistName; self.artistId = artistId
        self.kind = kind; self.thumbnail = thumbnail; self.year = year
        self.discoveredAt = discoveredAt; self.seen = seen
    }
}

// MARK: - Sharing, Remote Handoff & Collaborative Models

public struct RemoteDeviceState: Codable, Hashable, Sendable, Identifiable {
    public var deviceId: String
    public var name: String
    public var platform: String   // "ios", "ipados", "macos", "web"
    public var isPlaying: Bool
    public var track: Track?
    public var position: Double
    public var duration: Double
    public var queueCount: Int
    public var updatedAt: Int
    public var isActive: Bool

    public var id: String { deviceId }

    public init(deviceId: String, name: String, platform: String = "ios", isPlaying: Bool = false,
                track: Track? = nil, position: Double = 0, duration: Double = 0,
                queueCount: Int = 0, updatedAt: Int = 0, isActive: Bool = false) {
        self.deviceId = deviceId; self.name = name; self.platform = platform; self.isPlaying = isPlaying
        self.track = track; self.position = position; self.duration = duration
        self.queueCount = queueCount; self.updatedAt = updatedAt; self.isActive = isActive
    }
}

public struct ListeningRoom: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var code: String
    public var name: String
    public var hostName: String
    public var participants: [String]
    public var track: Track?
    public var position: Double
    public var isPlaying: Bool
    public var queue: [Track]
    public var updatedAt: Int

    public init(id: String, code: String, name: String, hostName: String, participants: [String] = [],
                track: Track? = nil, position: Double = 0, isPlaying: Bool = false,
                queue: [Track] = [], updatedAt: Int = 0) {
        self.id = id; self.code = code; self.name = name; self.hostName = hostName
        self.participants = participants; self.track = track; self.position = position
        self.isPlaying = isPlaying; self.queue = queue; self.updatedAt = updatedAt
    }
}

public struct CollaborativeTrack: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var track: Track
    public var addedBy: String
    public var addedAt: Int

    public init(id: String, track: Track, addedBy: String, addedAt: Int) {
        self.id = id; self.track = track; self.addedBy = addedBy; self.addedAt = addedAt
    }
}

public struct CollaborativePlaylist: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var code: String
    public var name: String
    public var description: String?
    public var contributors: [String]
    public var tracks: [CollaborativeTrack]
    public var updatedAt: Int

    public init(id: String, code: String, name: String, description: String? = nil,
                contributors: [String] = [], tracks: [CollaborativeTrack] = [], updatedAt: Int = 0) {
        self.id = id; self.code = code; self.name = name; self.description = description
        self.contributors = contributors; self.tracks = tracks; self.updatedAt = updatedAt
    }
}
