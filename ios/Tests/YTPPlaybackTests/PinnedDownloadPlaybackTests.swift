import Foundation
import Testing
import YTPCore
@testable import YTPPlayback

@Suite struct PinnedDownloadTestsPlayback {
    let clock = ManualClock(Date(timeIntervalSince1970: 1_800_000_000))

    private func makeDir() -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ytp-pinned-dl-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func purgeAndClearProtectPinnedDownloads() async throws {
        let dir = makeDir()
        let kv = MemoryKV([SettingsKey.audioCacheHours: "3"])
        let cache = AudioCacheStore(directory: dir, settings: kv, clock: clock)

        let pinnedFile = dir.appendingPathComponent("Artist - Pinned [pinned11111].m4a")
        let tempFile = dir.appendingPathComponent("Artist - Ephemeral [temp2222222].m4a")
        try Data(repeating: 0x11, count: 120).write(to: pinnedFile)
        try Data(repeating: 0x22, count: 80).write(to: tempFile)

        // Age both files far beyond retention (3h) + grace (30m).
        let oldDate = clock.now().addingTimeInterval(-24 * 3600)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: pinnedFile.path)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: tempFile.path)

        await cache.setPinnedProvider { ["pinned11111"] }
        await cache.purge()

        #expect(FileManager.default.fileExists(atPath: pinnedFile.path))
        #expect(!FileManager.default.fileExists(atPath: tempFile.path))
        #expect(await cache.cachedVideoIDs() == ["pinned11111"])
        #expect(await cache.totalSizeBytes() == 120)

        // Pinned downloads remain fresh/playable even when expired or under a low bitrate budget.
        #expect(await cache.freshFile(for: "pinned11111", budgetKbps: 48) == pinnedFile)
        #expect(await cache.freshVideoIDs().contains("pinned11111"))

        // Clearing temporary cache keeps pinned downloads intact.
        await cache.clear()
        #expect(FileManager.default.fileExists(atPath: pinnedFile.path))

        // Explicit remove deletes the file and updates index/size.
        await cache.remove(videoId: "pinned11111")
        #expect(!FileManager.default.fileExists(atPath: pinnedFile.path))
        #expect(await cache.cachedVideoIDs().isEmpty)
        #expect(await cache.totalSizeBytes() == 0)
    }

    @Test func storeDownloadedWorksEvenWhenAutoCacheIsOff() async throws {
        let dir = makeDir()
        let kv = MemoryKV([SettingsKey.audioCacheHours: "0"])
        let cache = AudioCacheStore(directory: dir, settings: kv, clock: clock)
        await cache.setPinnedProvider { ["dlTrack0001"] }

        let incoming = dir.appendingPathComponent("incoming.tmp")
        try Data(repeating: 0x55, count: 256).write(to: incoming)

        let stored = try await cache.storeDownloaded(
            videoId: "dlTrack0001",
            from: incoming,
            artist: "Band",
            title: "Offline Song"
        )
        #expect(FileManager.default.fileExists(atPath: stored.path))
        #expect(await cache.cachedVideoIDs() == ["dlTrack0001"])
        #expect(await cache.sizeBytes(for: ["dlTrack0001"]) == 256)
        #expect(await cache.freshFile(for: "dlTrack0001", budgetKbps: nil) == stored)
    }

    @Test func effectivePrefSelectsWifiVsCellular() {
        let prefs = DevicePrefs(wifiQuality: .high, cellularQuality: .low)
        #expect(QualityController.effectivePref(for: prefs, interface: .cellular) == .low)
        #expect(QualityController.effectivePref(for: prefs, interface: .wifi) == .high)
        #expect(QualityController.effectivePref(for: prefs, interface: .wired) == .high)
        #expect(QualityController.effectivePref(for: prefs, interface: .other) == .high)
        #expect(QualityController.effectivePref(for: prefs, interface: .unknown) == .high)

        let defaults = DevicePrefs.default
        #expect(QualityController.effectivePref(for: defaults, interface: .wifi) == .auto)
        #expect(QualityController.effectivePref(for: defaults, interface: .cellular) == .normal)
    }
}
