import Foundation
import Testing
import YTPCore
@testable import YTPPlayback

@Suite("Pinned (server-synced) cache files")
struct PinnedCacheTests {
    let clock = ManualClock(Date(timeIntervalSince1970: 1_800_000_000))

    func tempDir() -> URL {
        let d = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("pinned-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    func download(_ dir: URL) throws -> URL {
        let f = dir.appendingPathComponent("incoming-\(UUID().uuidString).part")
        try (Data("ID3".utf8) + Data(repeating: 1, count: 100)).write(to: f)
        return f
    }

    @Test func parsesServerStyleNames() {
        #expect(CacheNaming.cachedId(fileName: "Rick Astley - Never Gonna Give You Up [dQw4w9WgXcQ].mp3") == "dQw4w9WgXcQ")
        #expect(CacheNaming.cachedId(fileName: "A - T [dQw4w9WgXcQ].m4a") == "dQw4w9WgXcQ")
        #expect(CacheNaming.cachedId(fileName: "A - T [dQw4w9WgXcQ].wav") == nil)
    }

    @Test func pinnedMp3IsFreshWithRetentionZeroAndSurvivesPurgeAndClear() async throws {
        let dir = tempDir()
        let store = AudioCacheStore(directory: dir, settings: MemoryKV([SettingsKey.audioCacheHours: "0"]), clock: clock)
        let url = try await store.adoptPinned(videoId: "dQw4w9WgXcQ", from: download(dir), fileName: "A - T [dQw4w9WgXcQ].mp3")
        #expect(url.deletingLastPathComponent().lastPathComponent == "pinned")
        #expect(await store.freshFile(for: "dQw4w9WgXcQ", budgetKbps: nil) == url)
        let isFresh = await store.isFresh("dQw4w9WgXcQ")
        let ids = await store.freshVideoIDs()
        #expect(isFresh && ids.contains("dQw4w9WgXcQ"))
        // Far in the future: retention can't touch it.
        clock.advance(40 * 86_400)
        await store.purge()
        await store.clear()
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(await store.freshFile(for: "dQw4w9WgXcQ", budgetKbps: nil) == url)
        #expect(await store.stats().files == 0)    // stats count the cache root only
        // A fresh store indexes it again from disk.
        let again = AudioCacheStore(directory: dir, settings: MemoryKV([SettingsKey.audioCacheHours: "0"]), clock: clock)
        #expect(await again.freshFile(for: "dQw4w9WgXcQ", budgetKbps: nil) == url)
        let inv = await again.syncInventory()
        #expect(inv.count == 1 && inv[0].pinned && inv[0].bytes == 103)
    }

    @Test func rootM4aBeatsPinnedAndRemoveWorks() async throws {
        let dir = tempDir()
        let store = AudioCacheStore(directory: dir, settings: MemoryKV([SettingsKey.audioCacheHours: "-1"]), clock: clock)
        let pinned = try await store.adoptPinned(videoId: "dQw4w9WgXcQ", from: download(dir), fileName: "A - T [dQw4w9WgXcQ].mp3")
        let root = dir.appendingPathComponent("A - T [dQw4w9WgXcQ].m4a")
        try Data([1, 2, 3]).write(to: root)
        await store.rescan()
        #expect(await store.freshFile(for: "dQw4w9WgXcQ", budgetKbps: nil) == root)
        await store.removePinned(["dQw4w9WgXcQ"])
        #expect(!FileManager.default.fileExists(atPath: pinned.path))
        #expect(await store.freshFile(for: "dQw4w9WgXcQ", budgetKbps: nil) == root)
        #expect(await store.pinnedStats().files == 0)
        await #expect(throws: YTPError.self) { _ = try await store.adoptPinned(videoId: "aaaaaaaaaaa", from: self.download(dir), fileName: "../x [aaaaaaaaaaa].mp3") }
        await #expect(throws: YTPError.self) { _ = try await store.adoptPinned(videoId: "aaaaaaaaaaa", from: self.download(dir), fileName: "x [bbbbbbbbbbb].mp3") }
    }
}
