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

    @Test func youtubeVideoIdAndCacheFileDetection() {
        #expect(CacheNaming.youtubeVideoId(fileName: "Band - Song [dQw4w9WgXcQ].m4a") == "dQw4w9WgXcQ")
        #expect(CacheNaming.youtubeVideoId(fileName: "Band - Song [Live] [8AzwKXt0a3c].mp3") == "8AzwKXt0a3c")
        #expect(CacheNaming.youtubeVideoId(fileName: "[a-_9b0C1d2E].m4a") == "a-_9b0C1d2E")
        #expect(CacheNaming.isYouTubeCacheFile("Band - Song [dQw4w9WgXcQ].m4a"))
        #expect(CacheNaming.isYouTubeCacheFile("Band - Song [dQw4w9WgXcQ].mp3"))

        // Non-YouTube / user files must return nil / false.
        let nonYouTube = [
            "My Song.mp3",
            "Artist - Track [Remix].m4a",
            "Track [2024].mp3",
            "[a-_9].m4a",
            "Artist - Song [local_1234567890abcdef].m4a",
            "Artist - Song [plex_42].m4a",
            "Artist - Song [song_0123456789abcdef].m4a",
            "Band - Song [dQw4w9WgXcQ].wav",
            "Band - Song [dQw4w9WgXcQ].m4a.tmp",
        ]
        for name in nonYouTube {
            #expect(CacheNaming.youtubeVideoId(fileName: name) == nil, "unexpected YT id for \(name)")
            #expect(!CacheNaming.isYouTubeCacheFile(name), "unexpected YT cache file for \(name)")
        }
    }

    @Test func parseTrackExtractsArtistAndTitle() {
        let t1 = CacheNaming.parseTrack(fileName: "Band - Song [dQw4w9WgXcQ].m4a", videoId: "dQw4w9WgXcQ")
        #expect(t1.videoId == "dQw4w9WgXcQ" && t1.artist == "Band" && t1.title == "Song")

        let t2 = CacheNaming.parseTrack(fileName: "Band - Song [Live] - Acoustic [8AzwKXt0a3c].mp3", videoId: "8AzwKXt0a3c")
        #expect(t2.artist == "Band" && t2.title == "Song [Live] - Acoustic")

        let t3 = CacheNaming.parseTrack(fileName: "Solo Title [dQw4w9WgXcQ].m4a", videoId: "dQw4w9WgXcQ")
        #expect(t3.artist == "" && t3.title == "Solo Title")

        let t4 = CacheNaming.parseTrack(fileName: "[dQw4w9WgXcQ].m4a", videoId: "dQw4w9WgXcQ")
        #expect(t4.artist == "" && t4.title == "dQw4w9WgXcQ")

        let t5 = CacheNaming.parseTrack(fileName: "Dr. Dre - Still D.R.E. [dQw4w9WgXcQ].m4a", videoId: "dQw4w9WgXcQ")
        #expect(t5.artist == "Dr. Dre" && t5.title == "Still D.R.E.")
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
        let a = dir.appendingPathComponent("A - x [aaaaaaaaaaa].m4a")
        let b = dir.appendingPathComponent("B - y [bbbbbbbbbbb].m4a")
        let c = dir.appendingPathComponent("C - z [ccccccccccc].m4a")
        let part = dir.appendingPathComponent("D - w [ddddddddddd].100.part")
        for u in [a, b, c, part] { try Data([1]).write(to: u) }
        try setMTime(a, now.addingTimeInterval(-(3 * 3600 + 15 * 60)))   // within grace: kept, not fresh
        try setMTime(b, now.addingTimeInterval(-(3 * 3600 + 31 * 60)))   // past grace: deleted
        try setMTime(c, now.addingTimeInterval(-(10 * 3600)))            // protected: kept
        try setMTime(part, now.addingTimeInterval(-2 * 3600))            // idle part: deleted
        let s = store(hours: 3, dir: dir)
        await s.setProtected(["ccccccccccc"])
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
        #expect(await forever.freshVideoIDs().contains("aaaaaaaaaaa"))
    }

    @Test func lowerHoursPurgeExisting() async throws {
        let dir = tempDir()
        let kv = MemoryKV([SettingsKey.audioCacheHours: "24"])
        let s = AudioCacheStore(directory: dir, settings: kv, clock: clock)
        let a = dir.appendingPathComponent("[aaaaaaaaaaa].m4a")
        try Data([1]).write(to: a)
        try setMTime(a, clock.now().addingTimeInterval(-5 * 3600))
        await s.purge()
        #expect(FileManager.default.fileExists(atPath: a.path))
        kv.set(SettingsKey.audioCacheHours, "1")
        await s.purge()
        #expect(!FileManager.default.fileExists(atPath: a.path))
    }

    @Test func clearDeletesOnlyYouTubeFilesAndPreservesUserMusic() async throws {
        let dir = tempDir()
        let fm = FileManager.default
        let ytM4a = dir.appendingPathComponent("Artist - YT Song [dQw4w9WgXcQ].m4a")
        let ytMp3 = dir.appendingPathComponent("Artist - YT Server [abcdefghijk].mp3")
        let ytPart = dir.appendingPathComponent("Artist - YT Part [zzzzzzzzzzz].100.part")
        let userPlain = dir.appendingPathComponent("Song.mp3")
        let userRemix = dir.appendingPathComponent("Artist - Track [Remix].m4a")
        let userYear = dir.appendingPathComponent("Track [2024].mp3")
        let userLocal = dir.appendingPathComponent("Artist - Song [local_1234567890abcdef].m4a")
        let userPlex = dir.appendingPathComponent("Artist - Song [plex_42].m4a")
        let userSong = dir.appendingPathComponent("Artist - Song [song_0123456789abcdef].m4a")

        for u in [ytM4a, ytMp3, ytPart, userPlain, userRemix, userYear, userLocal, userPlex, userSong] {
            try Data([1, 2, 3]).write(to: u)
        }

        let s = store(hours: 3, dir: dir)
        let before = await s.stats()
        #expect(before.files == 2 && before.bytes == 6)

        await s.clear()

        #expect(!fm.fileExists(atPath: ytM4a.path))
        #expect(!fm.fileExists(atPath: ytMp3.path))
        #expect(!fm.fileExists(atPath: ytPart.path))

        for preserved in [userPlain, userRemix, userYear, userLocal, userPlex, userSong] {
            #expect(fm.fileExists(atPath: preserved.path), "non-YouTube file must not be deleted by clear(): \(preserved.lastPathComponent)")
        }
        let after = await s.stats()
        #expect(after.files == 0 && after.bytes == 0)
    }

    @Test func purgeDeletesOnlyExpiredYouTubeFilesAndPreservesUserMusic() async throws {
        let dir = tempDir()
        let fm = FileManager.default
        let old = clock.now().addingTimeInterval(-10 * 24 * 3600)

        let expiredYT = dir.appendingPathComponent("Artist - Old YT [dQw4w9WgXcQ].m4a")
        let userPlain = dir.appendingPathComponent("Song.mp3")
        let userRemix = dir.appendingPathComponent("Artist - Track [Remix].m4a")
        let userYear = dir.appendingPathComponent("Track [2024].mp3")
        let userLocal = dir.appendingPathComponent("Artist - Song [local_1234567890abcdef].m4a")
        let userPlex = dir.appendingPathComponent("Artist - Song [plex_42].m4a")
        let userTmp = dir.appendingPathComponent("UserNotes.tmp")

        for u in [expiredYT, userPlain, userRemix, userYear, userLocal, userPlex, userTmp] {
            try Data([1, 2, 3]).write(to: u)
            try setMTime(u, old)
        }

        let s = store(hours: 3, dir: dir)
        await s.purge()

        #expect(!fm.fileExists(atPath: expiredYT.path))
        for preserved in [userPlain, userRemix, userYear, userLocal, userPlex, userTmp] {
            #expect(fm.fileExists(atPath: preserved.path), "non-YouTube file must not be deleted by purge(): \(preserved.lastPathComponent)")
        }
    }

    @Test func allCachedEntriesReturnsRootAndSyncedDeduplicated() async throws {
        let dir = tempDir()
        let s = store(hours: -1, dir: dir)

        let rootOnly = dir.appendingPathComponent("A - One [aaaaaaaaaaa].m4a")
        let overlapRoot = dir.appendingPathComponent("C - Three [ccccccccccc].m4a")
        let userRemix = dir.appendingPathComponent("Artist - Track [Remix].m4a")
        try Data([1, 2]).write(to: rootOnly)
        try Data([3, 4]).write(to: overlapRoot)
        try Data([5, 6]).write(to: userRemix)

        let dl1 = dir.appendingPathComponent("dl1.part")
        let dl2 = dir.appendingPathComponent("dl2.part")
        try Data([7, 8]).write(to: dl1)
        try Data([9, 10]).write(to: dl2)
        let syncedOnly = try await s.adoptPinned(videoId: "bbbbbbbbbbb", from: dl1, fileName: "B - Two [bbbbbbbbbbb].mp3")
        _ = try await s.adoptPinned(videoId: "ccccccccccc", from: dl2, fileName: "C - Three [ccccccccccc].mp3")
        await s.rescan()

        let entries = await s.allCachedEntries()
        let byId = Dictionary(uniqueKeysWithValues: entries.map { ($0.videoId, $0.url) })
        #expect(entries.count == 3)
        #expect(byId["aaaaaaaaaaa"]?.standardizedFileURL == rootOnly.standardizedFileURL)
        #expect(byId["bbbbbbbbbbb"]?.standardizedFileURL == syncedOnly.standardizedFileURL)
        #expect(byId["ccccccccccc"]?.standardizedFileURL == overlapRoot.standardizedFileURL, "root entry takes precedence over synced")
        #expect(byId["Remix"] == nil)

        // Removing a file on disk is pruned by allCachedEntries().
        try FileManager.default.removeItem(at: rootOnly)
        let afterDelete = await s.allCachedEntries()
        #expect(afterDelete.count == 2)
        #expect(!afterDelete.contains(where: { $0.videoId == "aaaaaaaaaaa" }))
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
