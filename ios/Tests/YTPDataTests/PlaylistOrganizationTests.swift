import Foundation
import Testing
import YTPCore
@testable import YTPData

@Suite struct PlaylistOrganizationTests {

    private func makeStore() throws -> (Harness, PlaylistOrganizationStore) {
        let h = try Harness()
        let org = PlaylistOrganizationStore(db: h.services.store.db, clock: h.clock, changes: h.changes)
        return (h, org)
    }

    // MARK: - Folders CRUD

    @Test func foldersCRUDAndValidation() throws {
        let (_, org) = try makeStore()
        #expect(org.folders().isEmpty)

        let f1 = try org.createFolder(name: "  Workout  ")
        let f2 = try org.createFolder(name: "Chill")
        #expect(f1.name == "Workout")
        #expect(f2.name == "Chill")
        #expect(f1.sortOrder < f2.sortOrder)
        #expect(org.folders().map(\.name) == ["Workout", "Chill"])

        try org.renameFolder(id: f1.id, name: "Gym Mixes")
        #expect(org.folders().map(\.name) == ["Gym Mixes", "Chill"])

        #expect(throws: YTPError.badRequest("Folder name required")) {
            _ = try org.createFolder(name: "   ")
        }
        #expect(throws: YTPError.badRequest("Folder name required")) {
            try org.renameFolder(id: f1.id, name: "")
        }
        #expect(throws: YTPError.notFound("Folder not found")) {
            try org.renameFolder(id: 999_999, name: "Missing")
        }

        try org.deleteFolder(id: f1.id)
        #expect(org.folders().map(\.name) == ["Chill"])
    }

    @Test func deletingFolderClearsPlaylistFolderAssignment() async throws {
        let (h, org) = try makeStore()
        let pl = try await h.services.playlists.create(name: "Roadtrip", tracks: [T("v1", "Song 1")])
        let folder = try org.createFolder(name: "Driving")

        org.updateMeta(playlistId: pl.id, description: "Long highway drives", customCoverPath: "/tmp/cover.jpg", folderId: folder.id)
        #expect(org.meta(for: pl.id).folderId == folder.id)

        try org.deleteFolder(id: folder.id)
        let after = org.meta(for: pl.id)
        #expect(after.folderId == nil)
        #expect(after.description == "Long highway drives")
        #expect(after.customCoverPath == "/tmp/cover.jpg")
    }

    // MARK: - Playlist Metadata

    @Test func playlistMetaRoundTripAndPinning() async throws {
        let (h, org) = try makeStore()
        let p1 = try await h.services.playlists.create(name: "Focus", tracks: [])
        let p2 = try await h.services.playlists.create(name: "Party", tracks: [])
        let folder = try org.createFolder(name: "Work")

        // Default metadata when no row exists
        let def = org.meta(for: p1.id)
        #expect(def.playlistId == p1.id)
        #expect(def.description == nil)
        #expect(def.customCoverPath == nil)
        #expect(def.folderId == nil)
        #expect(!def.pinned)

        // Update metadata
        org.updateMeta(playlistId: p1.id, description: "  Deep work beats  ", customCoverPath: "/covers/1.jpg", folderId: folder.id)
        let m1 = org.meta(for: p1.id)
        #expect(m1.description == "Deep work beats")
        #expect(m1.customCoverPath == "/covers/1.jpg")
        #expect(m1.folderId == folder.id)
        #expect(!m1.pinned)

        // Pinning preserves existing metadata
        h.clock.advance(100)
        org.setPlaylistPinned(p1.id, pinned: true)
        let pinnedMeta = org.meta(for: p1.id)
        #expect(pinnedMeta.pinned)
        #expect(pinnedMeta.pinnedAt == h.clock.unixNow())
        #expect(pinnedMeta.description == "Deep work beats")
        #expect(pinnedMeta.customCoverPath == "/covers/1.jpg")
        #expect(pinnedMeta.folderId == folder.id)

        // setFolder preserves description & cover & pin
        org.setFolder(playlistId: p1.id, folderId: nil)
        let afterFolder = org.meta(for: p1.id)
        #expect(afterFolder.folderId == nil)
        #expect(afterFolder.description == "Deep work beats")
        #expect(afterFolder.customCoverPath == "/covers/1.jpg")
        #expect(afterFolder.pinned)

        // Unpin
        org.setPlaylistPinned(p1.id, pinned: false)
        #expect(!org.meta(for: p1.id).pinned)
        #expect(org.meta(for: p1.id).pinnedAt == 0)

        // allMeta
        org.updateMeta(playlistId: p2.id, description: "Weekend", customCoverPath: nil, folderId: nil)
        let all = org.allMeta()
        #expect(all.count == 2)
        #expect(all[p1.id]?.description == "Deep work beats")
        #expect(all[p2.id]?.description == "Weekend")
    }

    // MARK: - Pinned Items

    @Test func pinnedItemsToggleOrderAndUnpin() throws {
        let (h, org) = try makeStore()
        let artist = PinnedItem(kind: .artist, itemId: "radiohead", title: "Radiohead", subtitle: "Artist")
        let album = PinnedItem(kind: .album, itemId: "MPRE123", title: "In Rainbows", subtitle: "Radiohead", thumbnail: "https://img/1")
        let spotify = PinnedItem(kind: .spotifyPlaylist, itemId: "sp1", title: "Discover Weekly", subtitle: "Spotify")

        #expect(!org.isPinned(kind: .artist, itemId: "radiohead"))
        #expect(org.togglePin(artist) == true)
        #expect(org.isPinned(kind: .artist, itemId: "radiohead"))

        h.clock.advance(10)
        #expect(org.togglePin(album) == true)

        h.clock.advance(10)
        #expect(org.togglePin(spotify) == true)

        // Most recently pinned comes first
        let items = org.pinnedItems()
        #expect(items.map(\.itemId) == ["sp1", "MPRE123", "radiohead"])

        // Toggling an already-pinned item unpins it
        #expect(org.togglePin(album) == false)
        #expect(!org.isPinned(kind: .album, itemId: "MPRE123"))
        #expect(org.pinnedItems().map(\.itemId) == ["sp1", "radiohead"])

        // Direct unpin
        org.unpin(kind: .spotifyPlaylist, itemId: "sp1")
        #expect(org.pinnedItems().map(\.itemId) == ["radiohead"])
    }

    // MARK: - Duplicate Detection

    @Test func duplicateDetection() async throws {
        let (h, org) = try makeStore()
        let t1 = T("vidA", "Alpha", "Artist 1")
        let t2 = T("vidB", "Beta", "Artist 2")
        let t3 = T("vidC", "Gamma", "Artist 3")
        let playlist = try await h.services.playlists.create(name: "Mix", tracks: [t1, t2])

        #expect(org.duplicateVideoIDs(adding: [t3], to: playlist).isEmpty)
        #expect(org.duplicateVideoIDs(adding: [t2, t3], to: playlist) == Set(["vidB"]))
        #expect(org.duplicateVideoIDs(adding: [t1, t2, t3], to: playlist) == Set(["vidA", "vidB"]))
        #expect(org.duplicateVideoIDs(adding: [t1, t3], toPlaylistId: playlist.id) == Set(["vidA"]))
    }

    // MARK: - Sorting

    @Test func sortTracksAllOrders() {
        let tracks = [
            Track(videoId: "1", title: "zebra", artist: "Miles Davis", album: "A", duration: 300),
            Track(videoId: "2", title: "Alpha", artist: "aphex twin", album: "B", duration: 120),
            Track(videoId: "3", title: "Middle", artist: "Boards of Canada", album: "C", duration: nil),
            Track(videoId: "4", title: "Beta", artist: "Aphex Twin", album: "D", duration: 200),
        ]

        // Date Added (preserves order asc, reverses desc)
        #expect(PlaylistOrganizationStore.sortTracks(tracks, by: .dateAdded, ascending: true).map(\.videoId) == ["1", "2", "3", "4"])
        #expect(PlaylistOrganizationStore.sortTracks(tracks, by: .dateAdded, ascending: false).map(\.videoId) == ["4", "3", "2", "1"])

        // Title (case-insensitive)
        #expect(PlaylistOrganizationStore.sortTracks(tracks, by: .title, ascending: true).map(\.videoId) == ["2", "4", "3", "1"])
        #expect(PlaylistOrganizationStore.sortTracks(tracks, by: .title, ascending: false).map(\.videoId) == ["1", "3", "4", "2"])

        // Artist (tie-break by title)
        #expect(PlaylistOrganizationStore.sortTracks(tracks, by: .artist, ascending: true).map(\.videoId) == ["2", "4", "3", "1"])
        #expect(PlaylistOrganizationStore.sortTracks(tracks, by: .artist, ascending: false).map(\.videoId) == ["1", "3", "4", "2"])

        // Duration (nil always sinks to end)
        #expect(PlaylistOrganizationStore.sortTracks(tracks, by: .duration, ascending: true).map(\.videoId) == ["2", "4", "1", "3"])
        #expect(PlaylistOrganizationStore.sortTracks(tracks, by: .duration, ascending: false).map(\.videoId) == ["1", "4", "2", "3"])
    }

    @Test func sortLikedEntriesAllOrders() {
        let e1 = LikedEntry(id: 10, provider: "local", title: "Zed", artist: "Zeta", status: .matched,
                            track: Track(videoId: "v1", title: "Zed", artist: "Zeta", duration: 240))
        let e2 = LikedEntry(id: 20, provider: "local", title: "Apple", artist: "Beta", status: .matched,
                            track: Track(videoId: "v2", title: "Apple", artist: "Beta", duration: 90))
        let e3 = LikedEntry(id: 30, provider: "local", title: "Moon", artist: "Alpha", status: .matched,
                            track: Track(videoId: "v3", title: "Moon", artist: "Alpha", duration: nil))

        let list = [e2, e1, e3]
        #expect(PlaylistOrganizationStore.sortLikedEntries(list, by: .dateAdded, ascending: true).map(\.id) == [10, 20, 30])
        #expect(PlaylistOrganizationStore.sortLikedEntries(list, by: .dateAdded, ascending: false).map(\.id) == [30, 20, 10])
        #expect(PlaylistOrganizationStore.sortLikedEntries(list, by: .title, ascending: true).map(\.id) == [20, 30, 10])
        #expect(PlaylistOrganizationStore.sortLikedEntries(list, by: .title, ascending: false).map(\.id) == [10, 30, 20])
        #expect(PlaylistOrganizationStore.sortLikedEntries(list, by: .artist, ascending: true).map(\.id) == [30, 20, 10])
        #expect(PlaylistOrganizationStore.sortLikedEntries(list, by: .artist, ascending: false).map(\.id) == [10, 20, 30])
        #expect(PlaylistOrganizationStore.sortLikedEntries(list, by: .duration, ascending: true).map(\.id) == [20, 10, 30])
        #expect(PlaylistOrganizationStore.sortLikedEntries(list, by: .duration, ascending: false).map(\.id) == [10, 20, 30])
    }

    // MARK: - Grouping

    @Test func groupByArtistAndAlbum() {
        let entries: [LikedEntry] = [
            LikedEntry(id: 1, provider: "local", title: "Airbag", artist: "Radiohead", album: "OK Computer", status: .matched,
                       track: Track(videoId: "v1", title: "Airbag", artist: "Radiohead", album: "OK Computer", duration: 284, thumbnail: "https://img/okc")),
            LikedEntry(id: 2, provider: "local", title: "Paranoid Android", artist: "radiohead, Guest", album: "OK Computer", status: .matched,
                       track: Track(videoId: "v2", title: "Paranoid Android", artist: "radiohead, Guest", album: "OK Computer", duration: 383)),
            LikedEntry(id: 3, provider: "local", title: "Loose Single", artist: "Daft Punk", album: nil, status: .matched,
                       track: Track(videoId: "v3", title: "Loose Single", artist: "Daft Punk", album: nil, duration: 210, thumbnail: "https://img/dp")),
            LikedEntry(id: 4, provider: "local", title: "Greatest Track", artist: "Queen", album: "Greatest Hits", status: .matched,
                       track: Track(videoId: "v4", title: "Greatest Track", artist: "Queen", album: "Greatest Hits", duration: 200)),
            LikedEntry(id: 5, provider: "local", title: "Other Hit", artist: "Bon Jovi", album: "Greatest Hits", status: .matched,
                       track: Track(videoId: "v5", title: "Other Hit", artist: "Bon Jovi", album: "Greatest Hits", duration: 230)),
            LikedEntry(id: 6, provider: "local", title: "Missing", artist: "Ghost", album: "Void", status: .unmatched, track: nil),
        ]

        let artists = PlaylistOrganizationStore.groupByArtist(entries)
        #expect(artists.map(\.artist) == ["Bon Jovi", "Daft Punk", "Queen", "Radiohead"])
        let rh = artists.first { $0.artist == "Radiohead" }
        #expect(rh?.tracks.map(\.videoId) == ["v1", "v2"])
        #expect(rh?.thumbnail == "https://img/okc")

        let albums = PlaylistOrganizationStore.groupByAlbum(entries)
        #expect(albums.count == 3)
        // Sorted by album name then artist; same-named albums by different artists stay separate; nil album skipped
        #expect(albums[0].album == "Greatest Hits" && albums[0].artist == "Bon Jovi")
        #expect(albums[1].album == "Greatest Hits" && albums[1].artist == "Queen")
        #expect(albums[2].album == "OK Computer" && albums[2].artist == "Radiohead" && albums[2].tracks.count == 2)
    }

    // MARK: - Stats & Offline Helpers

    @Test func trackStatsAndExplicitDownloads() throws {
        let (h, org) = try makeStore()
        let db = h.services.store.db
        try db.execute("INSERT INTO history(video_id, played_at, source, profile) VALUES('v1', 1000, 'youtube', 'main')")
        try db.execute("INSERT INTO history(video_id, played_at, source, profile) VALUES('v1', 2500, 'cache', 'main')")

        let stats = org.trackPlayStats(videoId: "v1")
        #expect(stats.playCount == 2)
        #expect(stats.lastPlayedAt == 2500)

        let emptyStats = org.trackPlayStats(videoId: "never")
        #expect(emptyStats.playCount == 0)
        #expect(emptyStats.lastPlayedAt == nil)

        #expect(!org.isExplicitlyDownloaded(videoId: "v1"))
        try db.execute("INSERT INTO pinned_downloads(video_id, collection_id, added_at) VALUES('v1', NULL, 2500)")
        #expect(org.isExplicitlyDownloaded(videoId: "v1"))
        #expect(org.explicitlyDownloadedVideoIDs() == Set(["v1"]))
    }
}
