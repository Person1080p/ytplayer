import Foundation
import Testing
import YTPCore
@testable import YTPData

final class FakeHTTP: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [HTTPRequest] = []
    var handler: @Sendable (HTTPRequest) throws -> HTTPResponse = { _ in HTTPResponse(status: 404) }
    var requests: [HTTPRequest] { lock.withLock { _requests } }
    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        lock.withLock { _requests.append(request) }
        return try handler(request)
    }
    static func json(_ s: String, status: Int = 200) -> HTTPResponse { HTTPResponse(status: status, body: Data(s.utf8)) }
}

final class FakeYouTube: YouTubeMusicAPI, @unchecked Sendable {
    private let lock = NSLock()
    var songs: [String: [Track]] = [:]        // query -> results
    var videos: [String: [Track]] = [:]
    var radio: [String: [Track]] = [:]        // videoId -> results
    var liked: [Track] = []
    var info: [String: Track] = [:]
    var failSearch = false
    var failHistory = false
    private var _historyPings: [String] = []
    private var _songQueries: [String] = []
    var historyPings: [String] { lock.withLock { _historyPings } }
    var songQueries: [String] { lock.withLock { _songQueries } }

    func home(refresh: Bool) async throws -> HomeFeed { HomeFeed(shelves: [Shelf(title: "Quick picks", items: [HomeItem.song(Track(videoId: "dQw4w9WgXcQ", title: "Home", artist: "A"))])]) }
    func homeMore(token: String) async throws -> HomeFeed { HomeFeed() }
    func searchSongs(_ query: String, limit: Int) async throws -> [Track] {
        lock.withLock { _songQueries.append(query) }
        if failSearch { throw YTPError.network("offline") }
        return songs[query] ?? []
    }
    func searchVideos(_ query: String, limit: Int) async throws -> [Track] { videos[query] ?? [] }
    func searchAll(_ query: String, filter: SearchFilter?) async throws -> SearchResults {
        if failSearch { throw YTPError.network("offline") }
        return SearchResults(songs: songs[query] ?? [])
    }
    func artist(id: String) async throws -> ArtistPage { ArtistPage(id: id, name: "x") }
    func artistID(forName name: String) async throws -> String? { nil }
    func browseGrid(id: String, params: String?) async throws -> GridPage { GridPage() }
    func watchPlaylist(videoId: String?, playlistId: String?, limit: Int) async throws -> [Track] { radio[videoId ?? ""] ?? [] }
    func playlistTracks(id: String, limit: Int) async throws -> [Track] { [] }
    func playlistInfo(id: String) async throws -> HeaderInfo { HeaderInfo() }
    func podcast(id: String) async throws -> TrackPage { TrackPage() }
    func podcastMore(token: String) async throws -> TrackPage { TrackPage() }
    func songInfo(videoId: String) async throws -> Track {
        guard let t = info[videoId] else { throw YTPError.notFound("nope") }
        return t
    }
    func likedSongs(limit: Int) async throws -> [Track] { liked }
    func addToHistory(videoId: String) async throws {
        if failHistory { throw YTPError.network("offline") }
        lock.withLock { _historyPings.append(videoId) }
    }
}

final class FakeAuth: YouTubeAuthService, @unchecked Sendable {
    var current = YouTubeAuthState(authenticated: true, activeNow: true)
    func state() async -> YouTubeAuthState { current }
    func cookieHeader(from cookies: [BrowserCookie]) -> String? { nil }
    func signIn(cookies: [BrowserCookie]) async throws -> String { "x" }
    func signIn(cookieHeader: String) async throws -> String { "x" }
    func refresh(cookies: [BrowserCookie]) async throws -> Bool { false }
    func signOut() async {}
}

struct FakeAudioCache: AudioCacheService {
    var fresh: Set<String> = []
    func stats() async -> AudioCacheStats { AudioCacheStats() }
    func freshVideoIDs() async -> Set<String> { fresh }
    func purge() async {}
    func clear() async {}
}

struct Harness {
    let services: DataServices
    let youtube: FakeYouTube
    let auth: FakeAuth
    let http: FakeHTTP
    let clock: ManualClock
    let secrets: InMemorySecretStore
    let changes: ChangeBroadcaster
    var kv: any KeyValueStore { services.store.settings }

    init(cached: Set<String> = [], seed: UInt64 = 7) throws {
        clock = ManualClock()
        let store = try DataStore(url: nil, clock: clock)
        youtube = FakeYouTube(); auth = FakeAuth(); http = FakeHTTP(); secrets = InMemorySecretStore(); changes = ChangeBroadcaster()
        services = DataServices(store: store, youtube: youtube, youtubeAuth: auth, audioCache: FakeAudioCache(fresh: cached), http: http,
                                secrets: secrets, clock: clock, random: SeededRandom(seed: seed), changes: changes)
    }

    func setSources(_ list: [(SourceId, Bool)]) throws {
        var p = services.settings.prefs()
        p.sources = list.map { SourcePref(id: $0.0, on: $0.1) }
        _ = try services.settings.update(p)
    }

    func connectLastfm() {
        secrets.setSecret(SecretKey.lastfmApiKey, "key")
        secrets.setSecret(SecretKey.lastfmApiSecret, "secret")
        secrets.setSecret(SecretKey.lastfmSessionKey, "sk")
        kv.set(SettingsKey.lastfmUsername, "me")
    }
}

func T(_ id: String, _ title: String? = nil, _ artist: String = "Artist", duration: Int? = nil) -> Track {
    Track(videoId: id, title: title ?? id, artist: artist, duration: duration)
}

enum Fixture {
    static func url(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures").appendingPathComponent(name)
    }
    static func data(_ name: String) throws -> Data { try Data(contentsOf: url(name)) }
}

// MARK: - Binary builders for import fixtures

enum PlistNode {
    case string(String), uid(Int), array([PlistNode]), dict([(String, PlistNode)])
}

func buildBinaryPlist(_ root: PlistNode) -> [UInt8] {
    var objects: [[UInt8]] = []
    // flat list; refs resolved after allocation (object ref size 1, max 255 objects)
    func add(_ n: PlistNode) -> Int {
        switch n {
        case .string(let s):
            let b = Array(s.utf8)
            precondition(b.count < 256)
            objects.append(b.count < 15 ? [0x50 | UInt8(b.count)] + b : [0x5F, 0x10, UInt8(b.count)] + b)
            return objects.count - 1
        case .uid(let u):
            objects.append([0x80, UInt8(u)])
            return objects.count - 1
        case .array(let items):
            let refs = items.map(add)
            objects.append([0xA0 | UInt8(refs.count)] + refs.map { UInt8($0) })
            return objects.count - 1
        case .dict(let kv):
            let ks = kv.map { add(.string($0.0)) }
            let vs = kv.map { add($0.1) }
            objects.append([0xD0 | UInt8(kv.count)] + ks.map { UInt8($0) } + vs.map { UInt8($0) })
            return objects.count - 1
        }
    }
    let top = add(root)
    var out = Array("bplist00".utf8)
    var offsets: [Int] = []
    for o in objects { offsets.append(out.count); out += o }
    let tableOffset = out.count
    for o in offsets { out.append(UInt8(o)) }
    out += [0, 0, 0, 0, 0, 0, 1, 1]
    out += [0, 0, 0, 0, 0, 0, 0, UInt8(objects.count)]
    out += [0, 0, 0, 0, 0, 0, 0, UInt8(top)]
    out += [0, 0, 0, 0, 0, 0, UInt8(tableOffset >> 8), UInt8(tableOffset & 0xFF)]
    return out
}

func le16(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)] }
func le32(_ v: Int) -> [UInt8] { le16(v & 0xFFFF) + le16(v >> 16) }

/// A zip whose entries are (name, method, stored/compressed bytes, uncompressed size).
func buildZip(_ entries: [(name: String, method: Int, bytes: [UInt8], size: Int)]) -> [UInt8] {
    var out: [UInt8] = []
    var central: [UInt8] = []
    for e in entries {
        let offset = out.count
        let name = Array(e.name.utf8)
        out += le32(0x04034b50) + le16(20) + le16(0) + le16(e.method) + le16(0) + le16(0) + le32(0) + le32(e.bytes.count) + le32(e.size) + le16(name.count) + le16(0) + name + e.bytes
        central += le32(0x02014b50) + le16(20) + le16(20) + le16(0) + le16(e.method) + le16(0) + le16(0) + le32(0) + le32(e.bytes.count) + le32(e.size)
            + le16(name.count) + le16(0) + le16(0) + le16(0) + le16(0) + le32(0) + le32(offset) + name
    }
    let cdOffset = out.count
    out += central
    out += le32(0x06054b50) + le16(0) + le16(0) + le16(entries.count) + le16(entries.count) + le32(central.count) + le32(cdOffset) + le16(0)
    return out
}

let deflatedJSONBase64 = "i65WKs7PS/dLzE1VslLyK81NUtJRSiwqySwugYr5ZOZlZ+YpBCQWZSvV6qAod0vMzCvBqz4WAA=="
let gzippedJSONBase64 = "H4sIAAAAAAAC/4uuVirOz0v3S8xNVbJS8ivNTVLSUUosKsksLoGK+WTmZWfmKQQkFmUr1eqgKHdLzMwrwas+FgBpCVK5YAAAAA=="
