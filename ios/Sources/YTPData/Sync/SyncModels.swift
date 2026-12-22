import Foundation
import YTPCore

// Wire types of docs/SYNC.md §3. JSON is camelCase; unknown fields are ignored.

public enum SyncEntity: String, Sendable, CaseIterable {
    case liked, playlist, linked, spotify, history, setting
    case playlistFolder = "playlist_folder"
    case pin = "pin"
    case contentFilter = "content_filter"
    case followedArtist = "followed_artist"
    case newRelease = "new_release"
    case searchHistory = "search_history"
    case artworkOverride = "artwork_override"
    case scrobblePlaylist = "scrobble_playlist"
    case videoOverride = "video_override"
    case plexMatch = "plex_match"
    case sourceMatch = "source_match"
    case missingAudio = "missing_audio"
}

public struct SyncInfo: Codable, Hashable, Sendable {
    public struct CacheInfo: Codable, Hashable, Sendable {
        public var available: Bool
        public var hours: Int
        public var files: Int?
        public var bytes: Int64?
        public var uploads: Bool
        public var maxUploadBytes: Int64?
        public init(available: Bool = false, hours: Int = 3, files: Int? = nil, bytes: Int64? = nil, uploads: Bool = false, maxUploadBytes: Int64? = nil) {
            self.available = available; self.hours = hours; self.files = files; self.bytes = bytes
            self.uploads = uploads; self.maxUploadBytes = maxUploadBytes
        }
    }
    public var protocolVersion: Int
    public var serverId: String
    public var seq: Int
    public var minSeq: Int
    public var serverTimeMs: Int64
    public var accessTokenConfigured: Bool
    public var settingsKeys: [String]?
    public var cache: CacheInfo?

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol", serverId, seq, minSeq, serverTimeMs, accessTokenConfigured, settingsKeys, cache
    }
    public init(protocolVersion: Int = 1, serverId: String, seq: Int, minSeq: Int = 0, serverTimeMs: Int64,
                accessTokenConfigured: Bool, settingsKeys: [String]? = nil, cache: CacheInfo? = nil) {
        self.protocolVersion = protocolVersion; self.serverId = serverId; self.seq = seq; self.minSeq = minSeq
        self.serverTimeMs = serverTimeMs; self.accessTokenConfigured = accessTokenConfigured
        self.settingsKeys = settingsKeys; self.cache = cache
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        protocolVersion = try c.decode(Int.self, forKey: .protocolVersion)
        serverId = try c.decode(String.self, forKey: .serverId)
        seq = try c.decodeIfPresent(Int.self, forKey: .seq) ?? 0
        minSeq = try c.decodeIfPresent(Int.self, forKey: .minSeq) ?? 0
        serverTimeMs = try c.decode(Int64.self, forKey: .serverTimeMs)
        accessTokenConfigured = try c.decodeIfPresent(Bool.self, forKey: .accessTokenConfigured) ?? false
        settingsKeys = try c.decodeIfPresent([String].self, forKey: .settingsKeys)
        cache = try c.decodeIfPresent(CacheInfo.self, forKey: .cache)
    }
}

public struct SyncChange: Codable, Hashable, Sendable {
    public var seq: Int?
    public var entity: String
    public var key: String
    public var deleted: Bool
    /// Server-clock unix milliseconds.
    public var changedAt: Int64
    public var origin: String?
    public var data: JSONValue?

    public init(seq: Int? = nil, entity: String, key: String, deleted: Bool, changedAt: Int64, origin: String? = nil, data: JSONValue? = nil) {
        self.seq = seq; self.entity = entity; self.key = key; self.deleted = deleted
        self.changedAt = changedAt; self.origin = origin; self.data = data
    }

    enum CodingKeys: String, CodingKey { case seq, entity, key, deleted, changedAt, origin, data }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        seq = try c.decodeIfPresent(Int.self, forKey: .seq)
        entity = try c.decode(String.self, forKey: .entity)
        key = try c.decode(String.self, forKey: .key)
        deleted = try c.decodeIfPresent(Bool.self, forKey: .deleted) ?? false
        changedAt = try c.decode(Int64.self, forKey: .changedAt)
        origin = try c.decodeIfPresent(String.self, forKey: .origin)
        let d = try c.decodeIfPresent(JSONValue.self, forKey: .data)
        data = (d?.isNull ?? true) ? nil : d
    }

    /// `data` is always present on the wire (null for tombstones); `seq` and `origin` are server fields.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(entity, forKey: .entity)
        try c.encode(key, forKey: .key)
        try c.encode(deleted, forKey: .deleted)
        try c.encode(changedAt, forKey: .changedAt)
        try c.encode(data ?? .null, forKey: .data)
    }
}

public struct ChangesPage: Codable, Hashable, Sendable {
    public var since: Int
    public var next: Int
    public var hasMore: Bool
    public var minSeq: Int
    public var serverTimeMs: Int64?
    public var changes: [SyncChange]
    public init(since: Int, next: Int, hasMore: Bool, minSeq: Int = 0, serverTimeMs: Int64? = nil, changes: [SyncChange]) {
        self.since = since; self.next = next; self.hasMore = hasMore; self.minSeq = minSeq
        self.serverTimeMs = serverTimeMs; self.changes = changes
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        since = try c.decodeIfPresent(Int.self, forKey: .since) ?? 0
        next = try c.decode(Int.self, forKey: .next)
        hasMore = try c.decodeIfPresent(Bool.self, forKey: .hasMore) ?? false
        minSeq = try c.decodeIfPresent(Int.self, forKey: .minSeq) ?? 0
        serverTimeMs = try c.decodeIfPresent(Int64.self, forKey: .serverTimeMs)
        changes = try c.decodeIfPresent([SyncChange].self, forKey: .changes) ?? []
    }
    enum CodingKeys: String, CodingKey { case since, next, hasMore, minSeq, serverTimeMs, changes }
}

public struct PushRequest: Codable, Hashable, Sendable {
    public var deviceId: String
    public var changes: [SyncChange]
    public init(deviceId: String, changes: [SyncChange]) { self.deviceId = deviceId; self.changes = changes }
}

public struct PushResult: Codable, Hashable, Sendable {
    public var entity: String
    public var key: String
    /// `applied`, `stale` or `invalid`.
    public var status: String
    public var seq: Int?
    public var error: String?
    public init(entity: String, key: String, status: String, seq: Int? = nil, error: String? = nil) {
        self.entity = entity; self.key = key; self.status = status; self.seq = seq; self.error = error
    }
}

public struct PushResponse: Codable, Hashable, Sendable {
    public var serverTimeMs: Int64?
    public var results: [PushResult]
    public init(serverTimeMs: Int64? = nil, results: [PushResult]) { self.serverTimeMs = serverTimeMs; self.results = results }
}

public struct CacheListing: Codable, Hashable, Sendable {
    public struct File: Codable, Hashable, Sendable {
        public var videoId: String
        public var name: String
        public var bytes: Int64
        public var mtime: Int
        public init(videoId: String, name: String, bytes: Int64, mtime: Int) {
            self.videoId = videoId; self.name = name; self.bytes = bytes; self.mtime = mtime
        }
    }
    public var available: Bool
    public var hours: Int
    public var uploads: Bool
    public var maxUploadBytes: Int64
    public var files: [File]
    public init(available: Bool = true, hours: Int = 3, uploads: Bool = true, maxUploadBytes: Int64 = 209_715_200, files: [File] = []) {
        self.available = available; self.hours = hours; self.uploads = uploads; self.maxUploadBytes = maxUploadBytes; self.files = files
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        available = try c.decodeIfPresent(Bool.self, forKey: .available) ?? true
        hours = try c.decodeIfPresent(Int.self, forKey: .hours) ?? 3
        uploads = try c.decodeIfPresent(Bool.self, forKey: .uploads) ?? false
        maxUploadBytes = try c.decodeIfPresent(Int64.self, forKey: .maxUploadBytes) ?? 209_715_200
        files = try c.decodeIfPresent([File].self, forKey: .files) ?? []
    }
    enum CodingKeys: String, CodingKey { case available, hours, uploads, maxUploadBytes, files }
}

// MARK: - Entity data (pull and push are identical)

struct LikedData: Codable {
    var provider: String, providerId: String, title: String, artist: String
    var album: String?, duration: Int?, videoId: String?
    var status: String, addedAt: Int
    var track: Track?
}
struct PlaylistData: Codable {
    var uid: String, name: String, createdAt: Int, updatedAt: Int
    var items: [String], tracks: [Track]
    var folderUid: String?
    var description: String?
    var coverData: String?
    var pinned: Bool?
    var pinnedAt: Int?

    enum CodingKeys: String, CodingKey {
        case uid, name, createdAt, updatedAt, items, tracks
        case folderUid, description, coverData, pinned, pinnedAt
    }

    init(uid: String, name: String, createdAt: Int, updatedAt: Int, items: [String], tracks: [Track],
         folderUid: String? = nil, description: String? = nil, coverData: String? = nil,
         pinned: Bool? = nil, pinnedAt: Int? = nil) {
        self.uid = uid; self.name = name; self.createdAt = createdAt; self.updatedAt = updatedAt
        self.items = items; self.tracks = tracks
        self.folderUid = folderUid; self.description = description; self.coverData = coverData
        self.pinned = pinned; self.pinnedAt = pinnedAt
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(uid, forKey: .uid)
        try c.encode(name, forKey: .name)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(updatedAt, forKey: .updatedAt)
        try c.encode(items, forKey: .items)
        try c.encode(tracks, forKey: .tracks)
        try c.encode(folderUid, forKey: .folderUid)
        try c.encode(description, forKey: .description)
        try c.encode(coverData, forKey: .coverData)
        try c.encode(pinned, forKey: .pinned)
        try c.encode(pinnedAt, forKey: .pinnedAt)
    }
}
struct PlaylistFolderData: Codable {
    var uid: String, name: String, position: Int, createdAt: Int
}
struct PinData: Codable {
    var kind: String, itemId: String, title: String
    var subtitle: String?, thumbnail: String?
    var pinnedAt: Int
}
struct ContentFilterData: Codable {
    var kind: String, target: String, label: String, createdAt: Int
}
struct FollowedArtistData: Codable {
    var artistKey: String
    var channelId: String?
    var name: String
    var thumbnail: String?
    var followedAt: Int, lastChecked: Int
}
struct NewReleaseData: Codable {
    var id: String
    var artistId: String?
    var artistName: String, title: String, kind: String
    var year: String?, thumbnail: String?, browseId: String?
    var discoveredAt: Int
    var seen: Bool
}
struct SearchHistoryData: Codable {
    var query: String, searchedAt: Int
}
struct ArtworkOverrideData: Codable {
    var videoId: String, mode: String
    var url: String?
    var source: String
    var updatedAt: Int
}
struct ScrobblePlaylistData: Codable {
    var id: String, service: String, remoteId: String, name: String
    var creator: String?, thumbnail: String?
    var count: Int
    var tracks: [Track]
    var syncedAt: Int, addedAt: Int
}
struct VideoOverrideData: Codable {
    var videoId: String, targetId: String, at: Int
}
struct PlexMatchData: Codable {
    var videoId: String, matched: Bool
    var ratingKey: String?, partKey: String?, codec: String?, title: String?, artist: String?
    var checkedAt: Int, manual: Bool, version: Int
}
struct SourceMatchData: Codable {
    var source: String, videoId: String, matched: Bool
    var itemId: String?, codec: String?, title: String?, artist: String?
    var checkedAt: Int, manual: Bool, version: Int
}
struct MissingAudioData: Codable {
    var videoId: String, reason: String, at: Int
}
struct LinkedData: Codable {
    var id: String, title: String
    var subtitle: String?, thumbnail: String?
    var addedAt: Int
}
struct SpotifyData: Codable {
    var id: String, name: String
    var owner: String?, thumbnail: String?
    var count: Int, syncedAt: Int, addedAt: Int
    var playlist: SpotifyPlaylist
}
struct HistoryData: Codable {
    var profile: String, videoId: String, playedAt: Int, source: String
    var track: Track?
}
struct SettingData: Codable { var value: String }

// MARK: - Credentials (§6.2)

/// Keeps the bundle as raw JSON per service so the fingerprint covers exactly what the server sent.
public struct CredentialsBundle: Sendable {
    public var plex: JSONValue?
    public var lastfm: JSONValue?
    public var jellyfin: JSONValue?
    public var listenbrainz: JSONValue?
    public var librefm: JSONValue?
    public var customScrobble: JSONValue?
    public init(plex: JSONValue? = nil, lastfm: JSONValue? = nil, jellyfin: JSONValue? = nil,
                listenbrainz: JSONValue? = nil, librefm: JSONValue? = nil, customScrobble: JSONValue? = nil) {
        self.plex = plex; self.lastfm = lastfm; self.jellyfin = jellyfin
        self.listenbrainz = listenbrainz; self.librefm = librefm; self.customScrobble = customScrobble
    }
    public init(json: JSONValue) {
        func block(_ k: String) -> JSONValue? {
            guard let v = json[k], !v.isNull else { return Optional<JSONValue>.none }
            return v
        }
        plex = block("plex"); lastfm = block("lastfm"); jellyfin = block("jellyfin")
        listenbrainz = block("listenbrainz"); librefm = block("librefm"); customScrobble = block("customScrobble")
    }
    public func block(_ service: String) -> JSONValue? {
        switch service {
        case "plex": return plex
        case "lastfm": return lastfm
        case "jellyfin": return jellyfin
        case "listenbrainz": return listenbrainz
        case "librefm": return librefm
        case "customScrobble": return customScrobble
        default: return nil
        }
    }
}

enum CanonicalJSON {
    /// Sorted keys, no whitespace (the input of the credential fingerprints).
    static func string(_ v: JSONValue) -> String {
        switch v {
        case .null: return "null"
        case .bool(let b): return b ? "true" : "false"
        case .number(let d):
            if d == d.rounded(), abs(d) < 1e15 { return String(Int64(d)) }
            return String(d)
        case .string(let s):
            let data = (try? JSONEncoder().encode(s)) ?? Data("\"\"".utf8)
            return String(decoding: data, as: UTF8.self)
        case .array(let a): return "[" + a.map(string).joined(separator: ",") + "]"
        case .object: return "{" + v.sortedEntries.map { string(.string($0.key)) + ":" + string($0.value) }.joined(separator: ",") + "}"
        }
    }
    static func fingerprint(_ v: JSONValue) -> String { Digest.sha256Hex(string(v)) }
}

/// Streaming SHA-256 for files of up to 200 MiB (YTPCore's `Digest` hashes whole arrays).
struct StreamingSHA256 {
    private static let k: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ]
    private var h: [UInt32] = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]
    private var buffer: [UInt8] = []
    private var total: UInt64 = 0

    mutating func update(_ data: Data) {
        total &+= UInt64(data.count)
        buffer.append(contentsOf: data)
        let full = buffer.count / 64 * 64
        if full > 0 {
            buffer.withUnsafeBufferPointer { p in
                var off = 0
                while off < full { compress(UnsafeBufferPointer(rebasing: p[off..<off + 64])); off += 64 }
            }
            buffer.removeFirst(full)
        }
    }

    mutating func finish() -> [UInt8] {
        var tail = buffer
        tail.append(0x80)
        while tail.count % 64 != 56 { tail.append(0) }
        let bits = total &* 8
        for i in 0..<8 { tail.append(UInt8((bits >> UInt64(56 - 8 * i)) & 0xff)) }
        tail.withUnsafeBufferPointer { p in
            var off = 0
            while off < p.count { compress(UnsafeBufferPointer(rebasing: p[off..<off + 64])); off += 64 }
        }
        return h.flatMap { v in (0..<4).map { UInt8((v >> UInt32(24 - 8 * $0)) & 0xff) } }
    }

    private mutating func compress(_ m: UnsafeBufferPointer<UInt8>) {
        func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }
        var w = [UInt32](repeating: 0, count: 64)
        for i in 0..<16 { w[i] = UInt32(m[i * 4]) << 24 | UInt32(m[i * 4 + 1]) << 16 | UInt32(m[i * 4 + 2]) << 8 | UInt32(m[i * 4 + 3]) }
        for i in 16..<64 {
            let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
            let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
            w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
        }
        var a = h[0], b = h[1], c = h[2], d = h[3], e = h[4], f = h[5], g = h[6], hh = h[7]
        for i in 0..<64 {
            let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
            let ch = (e & f) ^ (~e & g)
            let t1 = hh &+ s1 &+ ch &+ Self.k[i] &+ w[i]
            let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
            let maj = (a & b) ^ (a & c) ^ (b & c)
            let t2 = s0 &+ maj
            hh = g; g = f; f = e; e = d &+ t1; d = c; c = b; b = a; a = t1 &+ t2
        }
        h[0] &+= a; h[1] &+= b; h[2] &+= c; h[3] &+= d; h[4] &+= e; h[5] &+= f; h[6] &+= g; h[7] &+= hh
    }

    /// SHA-256 hex of a file, read in 1 MiB chunks.
    static func hexOfFile(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var s = StreamingSHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { s.update(chunk) }
        return Digest.hex(s.finish())
    }
}
