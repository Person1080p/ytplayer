import Foundation
import Testing
import YTPCore
@testable import YTPData

/// A wall clock that is `skew` seconds off; `sleep` returns immediately.
final class SkewedClock: Clock, @unchecked Sendable {
    let skew: Double
    private let lock = NSLock()
    private var _sleeps: [Double] = []
    init(skew: Double = 0) { self.skew = skew }
    func now() -> Date { Date().addingTimeInterval(skew) }
    func sleep(seconds: Double) async throws { lock.withLock { _sleeps.append(seconds) } }
    var sleeps: [Double] { lock.withLock { _sleeps } }
}

final class FakeNetwork: NetworkConditions, @unchecked Sendable {
    private let lock = NSLock()
    private var _unmetered = true
    var unmetered: Bool { get { lock.withLock { _unmetered } } set { lock.withLock { _unmetered = newValue } } }
    var isUnmetered: Bool { get async { unmetered } }
    private var _access: LocalNetworkAccess = .unknown
    private var _checks: [String] = []
    var access: LocalNetworkAccess { get { lock.withLock { _access } } set { lock.withLock { _access = newValue } } }
    /// "host:port" of every Local Network check.
    var checks: [String] { lock.withLock { _checks } }
    func checkLocalNetwork(host: String, port: Int) async -> LocalNetworkAccess {
        lock.withLock { _checks.append("\(host):\(port)"); return _access }
    }
}

final class FakeFreeSpace: FreeSpaceProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var _bytes: Int64? = 100 * 1_073_741_824
    var bytes: Int64? { get { lock.withLock { _bytes } } set { lock.withLock { _bytes = newValue } } }
    func availableBytes() -> Int64? { bytes }
}

/// In-memory `AudioCacheSyncing`: the "root" and "pinned" files live under a temp dir.
final class FakeSyncCache: AudioCacheSyncing, @unchecked Sendable {
    let dir: URL
    private let lock = NSLock()
    private var files: [String: LocalCacheFile] = [:]
    private(set) var removed: [String] = []

    init() {
        dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ytp-fake-cache-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir.appendingPathComponent("pinned"), withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: dir) }

    /// A play copy (`.m4a`) in the root directory.
    @discardableResult
    func addPlayCopy(_ id: String, bytes: Int = 64, modified: Int = 1_700_000_000, name: String? = nil) -> URL {
        let url = dir.appendingPathComponent(name ?? "A - T [\(id)].m4a")
        var data = Data([0, 0, 0, 0x18]) + Data("ftypM4A ".utf8)
        data.append(Data(repeating: 7, count: max(0, bytes - data.count)))
        try? data.write(to: url)
        lock.withLock { files[id] = LocalCacheFile(videoId: id, url: url, bytes: Int64(data.count), modified: modified, pinned: false) }
        return url
    }

    func addPinned(_ id: String, bytes: Int, modified: Int) {
        let url = dir.appendingPathComponent("pinned/P [\(id)].mp3")
        try? Data(repeating: 1, count: bytes).write(to: url)
        lock.withLock { files[id] = LocalCacheFile(videoId: id, url: url, bytes: Int64(bytes), modified: modified, pinned: true) }
    }

    func syncInventory() async -> [LocalCacheFile] { lock.withLock { Array(files.values) } }

    func adoptPinned(videoId: String, from file: URL, fileName: String) async throws -> URL {
        let dest = dir.appendingPathComponent("pinned/\(fileName)")
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: file, to: dest)
        let size = (try? FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? NSNumber)??.int64Value ?? 0
        lock.withLock { files[videoId] = LocalCacheFile(videoId: videoId, url: dest, bytes: size, modified: Int(Date().timeIntervalSince1970), pinned: true) }
        return dest
    }

    func removePinned(_ videoIds: Set<String>?) async {
        lock.withLock {
            for (id, f) in files where f.pinned && (videoIds == nil || videoIds!.contains(id)) {
                try? FileManager.default.removeItem(at: f.url)
                files[id] = nil
                removed.append(id)
            }
        }
    }

    func pinnedStats() async -> (files: Int, bytes: Int64) {
        lock.withLock {
            let p = files.values.filter(\.pinned)
            return (p.count, p.reduce(0) { $0 + $1.bytes })
        }
    }

    var pinnedIds: Set<String> { lock.withLock { Set(files.values.filter(\.pinned).map(\.videoId)) } }
}

/// One phone: a full data layer (the `Harness`), plus a `SyncService` pointed at a fake server.
final class Device: @unchecked Sendable {
    let h: Harness
    let sync: SyncService
    let clock: SkewedClock
    let cache = FakeSyncCache()
    let network = FakeNetwork()
    let disk = FakeFreeSpace()
    let transfer: HTTPCacheTransfer
    var db: SQLiteDatabase { h.services.store.db }
    var kv: any KeyValueStore { h.kv }
    var settings: ServerSettings { ServerSettings(settings: h.kv, secrets: h.secrets) }

    /// `skewHours`: this phone's clock error. Its SQLite clock is skewed the same way (via the trigger clock expression),
    /// and the service corrects it with the offset it measures.
    init(server: FakeSyncServer, skewHours: Double = 0, url: String = "http://192.168.1.10:8080", token: String? = nil, seed: UInt64 = 7) throws {
        h = try Harness(seed: seed)
        clock = SkewedClock(skew: skewHours * 3600)
        transfer = HTTPCacheTransfer(http: server)
        sync = SyncService(store: h.services.store, settings: h.kv, secrets: h.secrets, http: server, clock: clock,
                           random: SeededRandom(seed: seed &+ 100), changes: h.changes, cache: cache, transfer: transfer, network: network,
                           freeSpace: disk)
        if skewHours != 0 {
            let base = "CAST((julianday('now') - 2440587.5) * 86400000.0 AS INTEGER) + \(Int64(skewHours * 3_600_000))"
            try SyncSchema.ensureTriggers(h.services.store.db, nowBaseSQL: base)
        }
        let s = ServerSettings(settings: h.kv, secrets: h.secrets)
        s.urls = [url]
        s.token = token
    }

    func count(_ sql: String, _ p: [any SQLBindable] = []) -> Int { Int((try? db.queryOne(sql, p))?[0].int ?? 0) }
    func pending() -> Int { count("SELECT COUNT(*) FROM sync_index WHERE pending=1") }
    func likedIDs() -> [String] { ((try? db.query("SELECT provider_id FROM liked ORDER BY provider_id")) ?? []).compactMap { $0[0].text } }
    func playlistNames() -> [String] { ((try? db.query("SELECT name FROM playlists ORDER BY name")) ?? []).compactMap { $0[0].text } }

    @discardableResult
    func syncNow() async -> SyncStatus { await sync.syncNow() }

    func like(_ id: String, title: String? = nil) async throws {
        _ = try await h.services.library.setLiked(T(id, title), liked: true)
    }
    func unlike(_ id: String) async throws {
        _ = try await h.services.library.setLiked(T(id), liked: false)
    }
}

extension SQLiteDatabase {
    /// Test shorthand: run one statement, ignore errors.
    func exec(_ sql: String, _ params: [any SQLBindable] = []) { _ = try? execute(sql, params) }
}
