import Foundation
import Testing
import YTPCore
@testable import YTPPlayback

@Suite("Visible cache folder, migration, folder modes")
struct VisibleCacheTests {
    let clock = ManualClock(Date(timeIntervalSince1970: 1_800_000_000))

    func tempDir() -> URL {
        let d = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("vis-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    func write(_ url: URL, _ n: Int = 10) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 7, count: n).write(to: url)
    }

    @Test func pathMapping() {
        let p = AppPaths(base: URL(fileURLWithPath: "/a/Support/YTP"), documents: URL(fileURLWithPath: "/a/Documents"))
        #expect(p.audioCache.path == "/a/Documents/Cache")
        #expect(p.appMusic.path == "/a/Documents/Music")
        #expect(p.database.path == "/a/Support/YTP/ytp.sqlite3")
        #expect(p.folderArt.path.hasPrefix("/a/Support/YTP/"))
        #expect(p.syncInbox.path.hasPrefix("/a/Support/YTP/"))
        #expect(p.legacyAudioCache.path == "/a/Support/YTP/audio-cache")
        #expect(CacheNaming.pinnedDirectoryName == "Synced")
    }

    @Test func migrationMovesIsIdempotentAndDropsPartials() throws {
        let root = tempDir()
        let legacy = root.appendingPathComponent("audio-cache"), dest = root.appendingPathComponent("Documents/Cache")
        try write(legacy.appendingPathComponent("A - T [dQw4w9WgXcQ].m4a"))
        try write(legacy.appendingPathComponent("pinned/B - U [abcdefghijk].mp3"))
        try write(legacy.appendingPathComponent("A - T [dQw4w9WgXcQ].123.part"))
        try write(legacy.appendingPathComponent(".sync-inbox/dl.part"))
        #expect(CacheMigration.migrate(from: legacy, to: dest) == 2)
        let fm = FileManager.default
        #expect(fm.fileExists(atPath: dest.appendingPathComponent("A - T [dQw4w9WgXcQ].m4a").path))
        #expect(fm.fileExists(atPath: dest.appendingPathComponent("Synced/B - U [abcdefghijk].mp3").path))
        #expect(!fm.fileExists(atPath: legacy.path))
        #expect(CacheMigration.migrate(from: legacy, to: dest) == 0)
    }

    @Test func migrationResumesAfterInterruption() throws {
        let root = tempDir()
        let legacy = root.appendingPathComponent("audio-cache"), dest = root.appendingPathComponent("Cache")
        try write(legacy.appendingPathComponent("A - T [dQw4w9WgXcQ].m4a"))
        try write(legacy.appendingPathComponent("C - V [zzzzzzzzzzz].m4a"))
        try write(dest.appendingPathComponent("A - T [dQw4w9WgXcQ].m4a"))   // moved earlier; the source is a leftover
        #expect(CacheMigration.migrate(from: legacy, to: dest) == 1)
        #expect(!FileManager.default.fileExists(atPath: legacy.path))
    }

    @Test func storeMigratesOnFirstScanAndKeepsPartsHidden() async throws {
        let root = tempDir()
        let legacy = root.appendingPathComponent("audio-cache"), dest = root.appendingPathComponent("Documents/Cache")
        try write(legacy.appendingPathComponent("A - T [dQw4w9WgXcQ].m4a"), 33)
        let store = AudioCacheStore(directory: dest, legacyDirectory: legacy, settings: MemoryKV([SettingsKey.audioCacheHours: "-1"]), clock: clock)
        let stats = await store.stats()
        #expect(stats.files == 1 && stats.bytes == 33)
        let part = await store.openPart(videoId: "abcdefghijk", total: 100, artist: "X", title: "Y", persist: true)
        #expect(part?.currentURL.deletingLastPathComponent().lastPathComponent == ".parts")
        let visible = try FileManager.default.contentsOfDirectory(atPath: dest.path).filter { !$0.hasPrefix(".") }
        #expect(visible == ["A - T [dQw4w9WgXcQ].m4a"])
    }

    @Test func deletingInFilesSelfHeals() async throws {
        let dir = tempDir().appendingPathComponent("Cache")
        let f = dir.appendingPathComponent("A - T [dQw4w9WgXcQ].m4a")
        try write(f)
        let store = AudioCacheStore(directory: dir, settings: MemoryKV([SettingsKey.audioCacheHours: "-1"]), clock: clock)
        #expect(await store.stats().files == 1)
        #expect(await store.freshVideoIDs().contains("dQw4w9WgXcQ"))
        try FileManager.default.removeItem(at: f)
        #expect(await store.freshVideoIDs().isEmpty)
        #expect(await store.stats().files == 0)
        #expect(await store.freshFile(for: "dQw4w9WgXcQ", budgetKbps: nil) == nil)
        // A song the user copies in with Files is picked up.
        try write(dir.appendingPathComponent("B - U [abcdefghijk].m4a"))
        #expect(await store.stats().files == 1)
    }

    @Test func folderModes() {
        #expect(FolderMode(stored: nil) == .picked)
        #expect(FolderMode(stored: "picked") == .picked)
        #expect(FolderMode(stored: FolderMode.appFolder(includeCache: true).stored) == .appFolder(includeCache: true))
        #expect(FolderMode(stored: "app") == .appFolder(includeCache: true))
        #expect(FolderMode(stored: "app+cache") == .appFolder(includeCache: true))
        let unifiedTop = FolderMode.appFolder(includeCache: true).includedTopLevel
        let legacyFlagTop = FolderMode.appFolder(includeCache: false).includedTopLevel
        #expect(unifiedTop == [FolderMode.musicFolderName, FolderMode.cacheFolderName])
        #expect(legacyFlagTop == [FolderMode.musicFolderName, FolderMode.cacheFolderName])
        #expect(FolderMode.isIncluded(relativePath: "Music/a.mp3", topLevel: unifiedTop))
        #expect(FolderMode.isIncluded(relativePath: "Cache/a.m4a", topLevel: unifiedTop))
        #expect(FolderMode.isIncluded(relativePath: "Cache/Synced/a.mp3", topLevel: unifiedTop))
        #expect(!FolderMode.isIncluded(relativePath: "stray.mp3", topLevel: unifiedTop))
        #expect(FolderMode.isIncluded(relativePath: "x.mp3", topLevel: nil))
        #expect(FolderMode.placeholderTarget(".Song.mp3.icloud") == "Song.mp3")
        #expect(FolderMode.placeholderTarget("Song.mp3") == nil)
    }
}
