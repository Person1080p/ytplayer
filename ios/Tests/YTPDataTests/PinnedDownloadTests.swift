import Foundation
import Testing
import YTPCore
@testable import YTPData

@Suite struct PinnedDownloadTests {
    @Test func pinUnpinAndQueryByCollection() throws {
        let clock = ManualClock(Date(timeIntervalSince1970: 1_700_000_000))
        let store = try DataStore(url: nil, clock: clock)
        let changes = ChangeBroadcaster()
        let pinned = PinnedDownloadStore(db: store.db, clock: clock, changes: changes)

        #expect(!pinned.isPinned("dQw4w9WgXcQ"))
        #expect(pinned.allPinnedIDs().isEmpty)

        pinned.pin(videoId: "dQw4w9WgXcQ", collectionId: "pl:1")
        #expect(pinned.isPinned("dQw4w9WgXcQ"))
        #expect(pinned.allPinnedIDs() == ["dQw4w9WgXcQ"])
        #expect(pinned.pinnedIDs(forCollection: "pl:1") == ["dQw4w9WgXcQ"])

        clock.advance(10)
        pinned.pin(videoIds: ["trackA00001", "trackB00002"], collectionId: "pl:2")
        #expect(pinned.allPinnedIDs() == ["dQw4w9WgXcQ", "trackA00001", "trackB00002"])
        #expect(Set(pinned.pinnedIDs(forCollection: "pl:2")) == ["trackA00001", "trackB00002"])

        // Re-pinning without collectionId preserves the existing collection association.
        clock.advance(5)
        pinned.pin(videoId: "dQw4w9WgXcQ", collectionId: nil)
        #expect(pinned.pinnedIDs(forCollection: "pl:1") == ["dQw4w9WgXcQ"])

        // Unpin single video
        pinned.unpin(videoId: "trackA00001")
        #expect(!pinned.isPinned("trackA00001"))
        #expect(pinned.pinnedIDs(forCollection: "pl:2") == ["trackB00002"])

        // Unpin entire collection
        pinned.unpin(collectionId: "pl:2")
        #expect(!pinned.isPinned("trackB00002"))
        #expect(pinned.allPinnedIDs() == ["dQw4w9WgXcQ"])

        // Unpin all
        pinned.unpinAll()
        #expect(pinned.allPinnedIDs().isEmpty)
        #expect(!pinned.isPinned("dQw4w9WgXcQ"))
    }

    @Test func allPinnedTracksResolvesMetadataNewestFirst() throws {
        let clock = ManualClock(Date(timeIntervalSince1970: 1_700_000_000))
        let store = try DataStore(url: nil, clock: clock)
        let changes = ChangeBroadcaster()
        let pinned = PinnedDownloadStore(db: store.db, clock: clock, changes: changes)

        let t1 = Track(videoId: "aaaaaaaaaaa", title: "First", artist: "Artist 1")
        let t2 = Track(videoId: "bbbbbbbbbbb", title: "Second", artist: "Artist 2")
        store.tracks.upsert([t1, t2])

        pinned.pin(videoId: t1.videoId)
        clock.advance(60)
        pinned.pin(videoId: t2.videoId)
        clock.advance(60)
        pinned.pin(videoId: "missingTrack") // not in tracks table

        let resolved = pinned.allPinnedTracks(using: store.tracks)
        #expect(resolved.map(\.videoId) == [t2.videoId, t1.videoId])
    }

    @Test func publishesDownloadChanges() async throws {
        let clock = ManualClock(Date(timeIntervalSince1970: 1_700_000_000))
        let store = try DataStore(url: nil, clock: clock)
        let changes = ChangeBroadcaster()
        let pinned = PinnedDownloadStore(db: store.db, clock: clock, changes: changes)

        let stream = changes.changes()
        var iterator = stream.makeAsyncIterator()

        pinned.pin(videoId: "abc12345678")
        let first = await iterator.next()
        #expect(first == .downloads)

        pinned.unpin(videoId: "abc12345678")
        let second = await iterator.next()
        #expect(second == .downloads)
    }

    @Test func devicePrefsOfflineAndQualityFieldsPersist() throws {
        let store = try DataStore(url: nil, clock: ManualClock())
        let changes = ChangeBroadcaster()
        let manager = SettingsManager(settings: store.settings, changes: changes)

        var d = manager.devicePrefs()
        #expect(!d.offlineMode)
        #expect(d.downloadOverWifiOnly)
        #expect(d.wifiQuality == .auto)
        #expect(d.cellularQuality == .normal)

        d.offlineMode = true
        d.downloadOverWifiOnly = false
        d.wifiQuality = .high
        d.cellularQuality = .low
        let saved = manager.update(d)

        #expect(saved.offlineMode == true)
        #expect(saved.downloadOverWifiOnly == false)
        #expect(saved.wifiQuality == .high)
        #expect(saved.cellularQuality == .low)
        #expect(manager.devicePrefs() == saved)

        // Updating `quality` independently must persist without being clobbered by `wifiQuality`.
        var d2 = manager.devicePrefs()
        d2.quality = .low
        let saved2 = manager.update(d2)
        #expect(saved2.quality == .low)
        #expect(saved2.wifiQuality == .high)
        #expect(saved2.cellularQuality == .low)
        #expect(manager.devicePrefs() == saved2)
    }
}
