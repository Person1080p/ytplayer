import Foundation
import Testing
import YTPCore
@testable import YTPPlayback

final class MemoryKV: KeyValueStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String]
    init(_ values: [String: String] = [:]) { self.values = values }
    func string(_ key: String) -> String? { lock.withLock { values[key] } }
    func set(_ key: String, _ value: String?) { lock.withLock { values[key] = value } }
    func deleteAll(withPrefix prefix: String) { lock.withLock { values = values.filter { !$0.key.hasPrefix(prefix) } } }
}

func tempDir() -> URL {
    let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ytp-b-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

func add(_ p: inout CachePart, _ a: Int64, _ b: Int64) -> Bool { p.add(a, b) }

@Suite struct CachePartTests {
    @Test func completesFromOutOfOrderOverlappingRanges() {
        var p = CachePart(total: 100)
        #expect(!add(&p, 0, 2))
        #expect(!add(&p, 50, 100))
        #expect(!add(&p, 0, 30))
        #expect(add(&p, 20, 60))
        #expect(!add(&p, 0, 100), "only reported complete once")
    }

    @Test func singleFullResponseCompletes() {
        var p = CachePart(total: 10)
        #expect(add(&p, 0, 10))
    }

    @Test func gapIsNotComplete() {
        var p = CachePart(total: 10)
        #expect(!add(&p, 0, 4))
        #expect(!add(&p, 5, 10))
        #expect(p.available(from: 2) == 2)
        #expect(p.available(from: 4) == 0)
        #expect(p.covers(5..<10))
        #expect(!p.covers(3..<6))
    }
}

@Suite struct CacheNamingTests {
    @Test func fileNamesAreReadableAndSafe() {
        #expect(CacheNaming.fileStem(videoId: "abc", artist: "Band", title: "Song") == "Band - Song [abc]")
        #expect(CacheNaming.fileStem(videoId: "abc", artist: nil, title: "Song") == "Song [abc]")
        #expect(CacheNaming.fileStem(videoId: "abc", artist: "  ", title: nil) == "[abc]")
        #expect(CacheNaming.fileStem(videoId: "abc", artist: "AC/DC", title: "What? \"Live\": Part 1 <Remix>...")
                == "AC-DC - What 'Live' - Part 1 Remix [abc]")
        let long = String(repeating: "ü", count: 200)
        let stem = CacheNaming.fileStem(videoId: "abc", artist: nil, title: long)
        #expect(stem.utf8.count <= CacheNaming.maxLabelBytes + " [abc]".utf8.count)
        #expect(stem.hasSuffix(" [abc]"))
        #expect(CacheNaming.safeName("a\\b|c  d\t e. ") == "a-b-c d e")
    }

    @Test func idsReadBackFromNames() {
        let name = CacheNaming.fileName(videoId: "8AzwKXt0a3c", artist: "Band", title: "Song [Live]")
        #expect(CacheNaming.cachedId(fileName: name) == "8AzwKXt0a3c")
        #expect(CacheNaming.cachedId(fileName: "Song [Live] [dQw4w9WgXcQ].m4a") == "dQw4w9WgXcQ")
        #expect(CacheNaming.cachedId(fileName: "[a-_9].m4a") == "a-_9")
        #expect(CacheNaming.cachedId(fileName: "Band - Song [bad id].m4a") == nil)
        #expect(CacheNaming.cachedId(fileName: "Band - Song [abc].m4a.tmp") == nil)
    }
}

@Suite struct RetentionTests {
    @Test func normalize() {
        #expect(CacheRetention.normalize(9999) == 720)
        #expect(CacheRetention.normalize(-5) == 0)
        #expect(CacheRetention.normalize(-1) == -1)
        #expect(CacheRetention.normalize(6) == 6)
    }

    @Test func freshness() {
        let three = CacheRetention(hours: 3)
        #expect(three.isFresh(age: 2 * 3600 + 59 * 60))
        #expect(!three.isFresh(age: 3 * 3600 + 60))
        #expect(!CacheRetention(hours: 0).isFresh(age: 0))
        #expect(CacheRetention(hours: -1).isFresh(age: 1e9))
        #expect(!CacheRetention(hours: 0).mayCache(total: 100))
        #expect(!three.mayCache(total: CacheRetention.maxSourceBytes + 1))
        #expect(three.mayCache(total: 1000))
    }

    @Test func deletionWithGrace() {
        let three = CacheRetention(hours: 3)
        #expect(!three.shouldDelete(age: 3 * 3600 + 15 * 60))
        #expect(three.shouldDelete(age: 3 * 3600 + 31 * 60))
        #expect(!CacheRetention(hours: -1).shouldDelete(age: 1e9))
        #expect(CacheRetention.shouldDeletePart(idle: 3601))
        #expect(!CacheRetention.shouldDeletePart(idle: 3599))
    }

    @Test func cacheOK() {
        #expect(CacheRetention.cacheOK(budgetKbps: nil))
        #expect(CacheRetention.cacheOK(budgetKbps: 128))
        #expect(CacheRetention.cacheOK(budgetKbps: 130))
        #expect(!CacheRetention.cacheOK(budgetKbps: 96))
    }
}

@Suite struct AudioCacheStoreTests {
    let clock = ManualClock(Date(timeIntervalSince1970: 1_800_000_000))

    func store(hours: Int, dir: URL) -> AudioCacheStore {
        AudioCacheStore(directory: dir, settings: MemoryKV([SettingsKey.audioCacheHours: String(hours)]), clock: clock)
    }

    func setMTime(_ url: URL, _ date: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    @Test func teeCompletesIntoCacheEntry() async throws {
        let dir = tempDir()
        let s = store(hours: 3, dir: dir)
        let part = try #require(await s.openPart(videoId: "dQw4w9WgXcQ", total: 10, artist: "Band", title: "Song", persist: true))
        #expect(part.persistent)
        #expect(!part.write(Data([5, 6, 7, 8, 9]), at: 5))
        #expect(part.read(at: 0, maxLength: 4) == nil)
        #expect(part.read(at: 6, maxLength: 10) == Data([6, 7, 8, 9]))
        #expect(part.write(Data([0, 1, 2, 3, 4, 99]), at: 0))   // the overlap is clipped by the ranges
        try await Task.sleep(nanoseconds: 50_000_000)
        let url = try #require(await s.freshFile(for: "dQw4w9WgXcQ", budgetKbps: nil))
        #expect(url.lastPathComponent == "Band - Song [dQw4w9WgXcQ].m4a")
        #expect(try Data(contentsOf: url).count == 10)
        #expect(await s.freshFile(for: "dQw4w9WgXcQ", budgetKbps: 96) == nil)
        #expect(await s.freshVideoIDs() == ["dQw4w9WgXcQ"])
        let stats = await s.stats()
        #expect(stats.files == 1 && stats.bytes == 10 && stats.hours == 3)
    }

    @Test func cacheOffGivesTemporaryBuffer() async throws {
        let dir = tempDir()
        let s = store(hours: 0, dir: dir)
        let part = try #require(await s.openPart(videoId: "abc", total: 4, artist: nil, title: nil, persist: true))
        #expect(!part.persistent)
        #expect(part.write(Data([1, 2, 3, 4]), at: 0))
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(part.completedURL?.pathExtension == "m4a")
        #expect(await s.freshFile(for: "abc", budgetKbps: nil) == nil)
        let tmp = try #require(part.completedURL)
        await s.release(videoId: "abc")
        #expect(!FileManager.default.fileExists(atPath: tmp.path))
    }

    @Test func purgeHonoursGraceProtectionAndForever() async throws {
        let dir = tempDir()
        let now = clock.now()
        let a = dir.appendingPathComponent("A - x [aaa].m4a")
        let b = dir.appendingPathComponent("B - y [bbb].m4a")
        let c = dir.appendingPathComponent("C - z [ccc].m4a")
        let part = dir.appendingPathComponent("D - w [ddd].100.part")
        for u in [a, b, c, part] { try Data([1]).write(to: u) }
        try setMTime(a, now.addingTimeInterval(-(3 * 3600 + 15 * 60)))   // within grace: kept, not fresh
        try setMTime(b, now.addingTimeInterval(-(3 * 3600 + 31 * 60)))   // past grace: deleted
        try setMTime(c, now.addingTimeInterval(-(10 * 3600)))            // protected: kept
        try setMTime(part, now.addingTimeInterval(-2 * 3600))            // idle part: deleted
        let s = store(hours: 3, dir: dir)
        await s.setProtected(["ccc"])
        #expect(await s.freshVideoIDs().isEmpty)
        await s.purge()
        let fm = FileManager.default
        #expect(fm.fileExists(atPath: a.path))
        #expect(!fm.fileExists(atPath: b.path))
        #expect(fm.fileExists(atPath: c.path))
        #expect(!fm.fileExists(atPath: part.path))

        let forever = store(hours: -1, dir: dir)
        await forever.purge()
        #expect(fm.fileExists(atPath: a.path))
        #expect(await forever.freshVideoIDs().contains("aaa"))
    }

    @Test func lowerHoursPurgeExisting() async throws {
        let dir = tempDir()
        let kv = MemoryKV([SettingsKey.audioCacheHours: "24"])
        let s = AudioCacheStore(directory: dir, settings: kv, clock: clock)
        let a = dir.appendingPathComponent("[aaa].m4a")
        try Data([1]).write(to: a)
        try setMTime(a, clock.now().addingTimeInterval(-5 * 3600))
        await s.purge()
        #expect(FileManager.default.fileExists(atPath: a.path))
        kv.set(SettingsKey.audioCacheHours, "1")
        await s.purge()
        #expect(!FileManager.default.fileExists(atPath: a.path))
    }

    @Test func totalChangeStartsNewPartAndBigFilesAreNotKept() async throws {
        let dir = tempDir()
        let s = store(hours: 3, dir: dir)
        let p1 = try #require(await s.openPart(videoId: "abc", total: 10, artist: nil, title: nil, persist: true))
        let again = try #require(await s.openPart(videoId: "abc", total: 10, artist: nil, title: nil, persist: true))
        #expect(p1 === again)
        let p2 = try #require(await s.openPart(videoId: "abc", total: 20, artist: nil, title: nil, persist: true))
        #expect(p1 !== p2)
        let big = try #require(await s.openPart(videoId: "big", total: CacheRetention.maxSourceBytes + 1, artist: nil, title: nil, persist: true))
        #expect(!big.persistent)
    }
}
