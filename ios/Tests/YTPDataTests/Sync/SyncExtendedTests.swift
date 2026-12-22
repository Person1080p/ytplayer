import Foundation
import Testing
import YTPCore
@testable import YTPData

@Suite("Extended two-way sync (v2 entities, meta, triggers, credentials)", .serialized)
struct SyncExtendedTests {
    let vid1 = "aaaaaaaaaaa", vid2 = "bbbbbbbbbbb", vid3 = "ccccccccccc"

    // MARK: - 1. Trigger v1 -> v2 Migration & Backfill

    @Test func upgradesTriggersV1ToV2AddsFolderUidAndBackfillsAllNewEntities() throws {
        let db = try SQLiteDatabase(path: nil)
        try db.executeScript(Schema.v1)
        // Simulate an already-v2 DB created under triggersVersion "1" (no playlist_folders.uid column yet).
        try db.executeScript(SyncSchema.tablesSQL(.ios))
        try db.executeScript("ALTER TABLE playlists ADD COLUMN uid TEXT")
        try db.executeScript("CREATE UNIQUE INDEX IF NOT EXISTS playlists_uid ON playlists(uid)")
        try db.executeScript("CREATE INDEX IF NOT EXISTS history_key ON history(profile, video_id, played_at)")
        try db.executeScript("PRAGMA user_version = 2")
        // Leave a stale v1-era dummy trigger to verify cleanup.
        try db.executeScript("CREATE TRIGGER sync_stale_v1 AFTER INSERT ON liked BEGIN SELECT 1; END;")
        try db.execute("INSERT INTO settings(key,value) VALUES('sync.triggers_version','1')")
        try db.execute("INSERT INTO settings(key,value) VALUES('prefs.artwork_sources','[{\"id\":\"itunes\",\"on\":true}]'),('scrobble.target.listenbrainz.enabled','1'),('scrobble.target.custom.sync_mode','both')")

        // Populate existing rows in every newly synced table + an already-synced playlist with playlist_meta.
        let pUid = "0123456789abcdef0123456789abcdef"
        try db.execute("INSERT INTO playlists(id,name,created_at,updated_at,uid) VALUES(1,'Chill',100,200,?1)", [pUid])
        try db.execute("INSERT INTO sync_index(entity,key,seq,changed_at,deleted,pending) VALUES('playlist',?1,5,200000,0,0)", [pUid])
        try db.execute("UPDATE sync_counter SET seq = 5 WHERE id = 1")

        try db.execute("INSERT INTO playlist_folders(id,name,sort_order,created_at) VALUES(10,'Favorites',2,150)")
        try db.execute("INSERT INTO playlist_meta(playlist_id,description,cover_path,folder_id,pinned,pinned_at) VALUES(1,'Late night',NULL,10,1,300)")
        try db.execute("INSERT INTO pinned_items(kind,item_id,title,subtitle,thumbnail,pinned_at) VALUES('playlist','1','Chill',NULL,NULL,300),('artist','UC123','Band',NULL,NULL,301)")
        try db.execute("INSERT INTO content_filters(kind,key,label,created_at) VALUES('hidden_track',?1,'Song 1',400),('disliked_track',?2,'Song 2',401),('blocked_artist','bad band','Bad Band',402)", [vid1, vid2])
        try db.execute("INSERT INTO followed_artists(artist_key,artist_id,name,thumbnail,followed_at,last_checked_at) VALUES('daft punk','UCdp','Daft Punk','https://img/dp.jpg',500,550)")
        try db.execute("INSERT INTO new_releases(id,title,artist_name,artist_id,kind,thumbnail,year,discovered_at,seen) VALUES('MPREb_1','Album X','Daft Punk','UCdp','album','https://img/a.jpg','2026',600,0)")
        try db.execute("INSERT INTO search_history(query,searched_at) VALUES('synthwave',700)")
        try db.execute("INSERT INTO artwork_overrides(video_id,url,source,at) VALUES(?1,'https://img/c.jpg','itunes',800),(?2,NULL,'original',801)", [vid1, vid2])
        let sp = ScrobblePlaylist(id: "listenbrainz:pl-1", serviceId: "listenbrainz", remoteId: "pl-1", name: "Weekly", creator: "lb", tracks: [T(vid1)], syncedAt: 900)
        let spJSON = String(decoding: try JSONEncoder().encode(sp), as: UTF8.self)
        try db.execute("INSERT INTO scrobble_playlists(id,service,remote_id,name,creator,thumbnail,count,data,synced_at,added_at) VALUES('listenbrainz:pl-1','listenbrainz','pl-1','Weekly','lb',NULL,1,?1,900,850)", [spJSON])
        try db.execute("INSERT INTO video_overrides(video_id,target_id,at) VALUES(?1,?2,1000)", [vid1, vid2])
        // Manual vs automatic matches: only manual=1 should be backfilled.
        try db.execute("INSERT INTO plex_matches(video_id,matched,rating_key,part_key,codec,title,artist,checked_at,manual,version) VALUES(?1,1,'rk1','/p1','flac','T','A',1100,1,2),(?2,1,'rk2','/p2','mp3','T2','A2',1101,0,2)", [vid1, vid2])
        try db.execute("INSERT INTO source_matches(source,video_id,matched,item_id,codec,title,artist,checked_at,manual,version) VALUES('jellyfin',?1,1,'jf1','opus','T','A',1200,1,1),('jellyfin',?2,1,'jf2','aac','T2','A2',1201,0,1)", [vid1, vid2])
        try db.execute("INSERT INTO missing_audio(video_id,reason,at) VALUES(?1,'gone',1300)", [vid3])

        // Run upgrade via ensureTriggers (as Schema.migrate does on existing v2 DBs).
        try SyncSchema.ensureTriggers(db)

        // Triggers version bumped & stale trigger removed.
        #expect(try db.queryOne("SELECT value FROM settings WHERE key='sync.triggers_version'")?[0].text == "2")
        #expect(try db.queryOne("SELECT COUNT(*) FROM sqlite_master WHERE type='trigger' AND name='sync_stale_v1'")?[0].int == 0)
        #expect(try db.queryOne("SELECT COUNT(*) FROM sqlite_master WHERE type='trigger'")?[0].int == Int64(SyncSchema.specs().count + 2))

        // playlist_folders gained uid and backfilled it.
        let folderUid = try #require(try db.queryOne("SELECT uid FROM playlist_folders WHERE id=10")?[0].text)
        #expect(EntityCodec.validUID(folderUid))

        // Verify every new entity + newly allowed setting + existing playlist_meta is pending in sync_index.
        let rows = try db.query("SELECT entity, key, seq, pending, deleted FROM sync_index")
        let byEntity = Dictionary(grouping: rows, by: { $0[0].text ?? "" })
        #expect(byEntity["playlist_folder"]?.map { $0[1].text } == [folderUid])
        #expect(Set(byEntity["pin"]?.compactMap { $0[1].text } ?? []) == ["playlist\u{1F}\(pUid)", "artist\u{1F}UC123"])
        #expect(Set(byEntity["content_filter"]?.compactMap { $0[1].text } ?? []) == ["hide\u{1F}\(vid1)", "dislike\u{1F}\(vid2)", "block_artist\u{1F}bad band"])
        #expect(byEntity["followed_artist"]?.map { $0[1].text } == ["daft punk"])
        #expect(byEntity["new_release"]?.map { $0[1].text } == ["MPREb_1"])
        #expect(byEntity["search_history"]?.map { $0[1].text } == ["synthwave"])
        #expect(Set(byEntity["artwork_override"]?.compactMap { $0[1].text } ?? []) == [vid1, vid2])
        #expect(byEntity["scrobble_playlist"]?.map { $0[1].text } == ["listenbrainz:pl-1"])
        #expect(byEntity["video_override"]?.map { $0[1].text } == [vid1])
        #expect(byEntity["plex_match"]?.map { $0[1].text } == [vid1])
        #expect(byEntity["source_match"]?.map { $0[1].text } == ["jellyfin\u{1F}\(vid1)"])
        #expect(byEntity["missing_audio"]?.map { $0[1].text } == [vid3])
        #expect(Set(byEntity["setting"]?.compactMap { $0[1].text } ?? []) == [
            "prefs.artwork_sources", "scrobble.target.listenbrainz.enabled", "scrobble.target.custom.sync_mode",
        ])
        // Playlist with playlist_meta was marked pending and bumped above old seq 5.
        let plRow = try #require(byEntity["playlist"]?.first)
        #expect(plRow[3].int == 1 && (plRow[2].int ?? 0) > 5)

        // All seqs are unique and strictly positive; sync_counter matches MAX(seq).
        let seqs = rows.compactMap { $0[2].int }
        #expect(seqs.allSatisfy { $0 > 0 } && Set(seqs).count == seqs.count)
        #expect(try db.queryOne("SELECT seq FROM sync_counter WHERE id=1")?[0].int == seqs.max())

        // Second call is an idempotent no-op.
        let countBefore = rows.count
        let seqBefore = seqs.max()
        try SyncSchema.ensureTriggers(db)
        #expect(try db.queryOne("SELECT COUNT(*) FROM sync_index")?[0].int == Int64(countBefore))
        #expect(try db.queryOne("SELECT seq FROM sync_counter WHERE id=1")?[0].int == seqBefore)
    }

    // MARK: - 2. EntityCodec Round-Trip for All 12 New Entities + Extended Playlist

    @Test func entityCodecRoundTripsAllNewEntitiesAndDeletes() throws {
        let dirA = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ytp-sync-a-\(UUID().uuidString)", isDirectory: true)
        let dirB = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ytp-sync-b-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirB)
        }
        try FileManager.default.createDirectory(at: dirA.appendingPathComponent("playlist-covers", isDirectory: true), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirA.appendingPathComponent("custom-art", isDirectory: true), withIntermediateDirectories: true)

        let storeA = try DataStore(url: nil)
        let storeB = try DataStore(url: nil)
        let codecA = EntityCodec(db: storeA.db, baseDirectory: dirA)
        let codecB = EntityCodec(db: storeB.db, baseDirectory: dirB)
        let dbA = storeA.db, dbB = storeB.db

        // Helper: read from A, validate, apply to B (muted), then verify delete tombstone on B.
        func transfer(_ entity: String, _ key: String, verify: () throws -> Void) throws {
            guard case .data(let payload) = codecA.read(entity: entity, key: key) else {
                Issue.record("expected .data reading \(entity) \(key)")
                return
            }
            let up = SyncChange(entity: entity, key: key, deleted: false, changedAt: 1000, data: payload)
            #expect(EntityCodec.validate(up) == nil, "validation failed for \(entity): \(EntityCodec.validate(up) ?? "")")
            try SyncStore(db: dbB).muted {
                let r = try codecB.apply(up, now: 2000)
                #expect(r == .applied)
            }
            try verify()
        }

        func transferDelete(_ entity: String, _ key: String) throws {
            let del = SyncChange(entity: entity, key: key, deleted: true, changedAt: 2000)
            #expect(EntityCodec.validate(del) == nil, "delete validation failed for \(entity): \(EntityCodec.validate(del) ?? "")")
            try SyncStore(db: dbB).muted {
                let r = try codecB.apply(del, now: 2000)
                #expect(r == .applied)
            }
        }

        // Seed track & custom cover files on A.
        storeA.tracks.upsert([Track(videoId: vid1, title: "Track One", artist: "Artist One", album: "Alb", duration: 210)])
        let fakeJPEG = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46])
        let coverFile = dirA.appendingPathComponent("playlist-covers/1.jpg")
        try fakeJPEG.write(to: coverFile)
        let customArtFile = dirA.appendingPathComponent("custom-art/photo1.jpg")
        try fakeJPEG.write(to: customArtFile)

        // 1. playlist_folder
        let orgA = PlaylistOrganizationStore(db: dbA, clock: ManualClock(), changes: ChangeBroadcaster())
        let folder = try orgA.createFolder(name: "Workout")
        let folderUid = try #require(try dbA.queryOne("SELECT uid FROM playlist_folders WHERE id=?1", [folder.id])?[0].text)
        try transfer("playlist_folder", folderUid) {
            let r = try #require(try dbB.queryOne("SELECT name, sort_order FROM playlist_folders WHERE uid=?1", [folderUid]))
            #expect(r[0].text == "Workout" && r[1].int == 0)
        }

        // 2. playlist with extended metadata (folderUid, description, coverData, pinned, pinnedAt)
        try dbA.execute("INSERT INTO playlists(id,name,created_at,updated_at) VALUES(1,'Gym Mix',100,200)")
        try dbA.execute("INSERT INTO playlist_items(playlist_id,pos,video_id) VALUES(1,0,?1)", [vid1])
        orgA.updateMeta(playlistId: 1, description: "High energy", customCoverPath: coverFile.path, folderId: folder.id)
        orgA.setPlaylistPinned(1, pinned: true)
        let plUid = try #require(try dbA.queryOne("SELECT uid FROM playlists WHERE id=1")?[0].text)
        try transfer("playlist", plUid) {
            let pidB = try #require(try dbB.queryOne("SELECT id FROM playlists WHERE uid=?1", [plUid])?[0].int)
            let fidB = try #require(try dbB.queryOne("SELECT id FROM playlist_folders WHERE uid=?1", [folderUid])?[0].int)
            let m = try #require(try dbB.queryOne("SELECT description, cover_path, folder_id, pinned FROM playlist_meta WHERE playlist_id=?1", [pidB]))
            #expect(m[0].text == "High energy")
            #expect(m[2].int == fidB)
            #expect(m[3].int == 1)
            let savedRelPath = try #require(m[1].text)
            let savedBytes = try Data(contentsOf: dirB.appendingPathComponent(savedRelPath))
            #expect(savedBytes == fakeJPEG)
        }

        // 3. pin (both playlist UID-translated and non-playlist)
        _ = orgA.togglePin(PinnedItem(kind: .playlist, itemId: "1", title: "Gym Mix", pinnedAt: 500))
        _ = orgA.togglePin(PinnedItem(kind: .album, itemId: "MPREb_alb", title: "Discovery", subtitle: "Daft Punk", thumbnail: "https://img/d.jpg", pinnedAt: 501))
        try transfer("pin", "playlist\u{1F}\(plUid)") {
            let pidB = try #require(try dbB.queryOne("SELECT id FROM playlists WHERE uid=?1", [plUid])?[0].int)
            let row = try dbB.queryOne("SELECT title, pinned_at FROM pinned_items WHERE kind='playlist' AND item_id=?1", [String(pidB)])
            #expect(row?[0].text == "Gym Mix" && row?[1].int == 500)
        }
        try transfer("pin", "album\u{1F}MPREb_alb") {
            let row = try dbB.queryOne("SELECT title, subtitle FROM pinned_items WHERE kind='album' AND item_id='MPREb_alb'")
            #expect(row?[0].text == "Discovery" && row?[1].text == "Daft Punk")
        }

        // 4. content_filter (all 3 kinds mapped iOS <-> wire)
        let cfA = ContentFilterStore(db: dbA, clock: ManualClock())
        cfA.hideTrack(T(vid1, "Hidden Song", "Artist"))
        cfA.dislikeTrack(T(vid2, "Disliked Song", "Artist"))
        cfA.blockArtist("Noise Band")
        try transfer("content_filter", "hide\u{1F}\(vid1)") {
            let k = try dbB.queryOne("SELECT kind, label FROM content_filters WHERE key=?1", [vid1])?[0].text
            #expect(k == "hidden_track")
        }
        try transfer("content_filter", "dislike\u{1F}\(vid2)") {
            let k = try dbB.queryOne("SELECT kind FROM content_filters WHERE key=?1", [vid2])?[0].text
            #expect(k == "disliked_track")
        }
        try transfer("content_filter", "block_artist\u{1F}noise band") {
            let k = try dbB.queryOne("SELECT kind, label FROM content_filters WHERE key='noise band'")?[0].text
            #expect(k == "blocked_artist")
        }

        // 5. followed_artist
        let faA = FollowedArtistsStore(db: dbA, clock: ManualClock())
        faA.follow(name: "Daft Punk", artistId: "UCdp", thumbnail: "https://img/dp.jpg")
        try transfer("followed_artist", "daft punk") {
            let r = try #require(try dbB.queryOne("SELECT artist_id, name, thumbnail FROM followed_artists WHERE artist_key='daft punk'"))
            #expect(r[0].text == "UCdp" && r[1].text == "Daft Punk" && r[2].text == "https://img/dp.jpg")
        }

        // 6. new_release
        try dbA.execute("INSERT INTO new_releases(id,title,artist_name,artist_id,kind,thumbnail,year,discovered_at,seen) VALUES('MPREb_new','RAM','Daft Punk','UCdp','album','https://img/ram.jpg','2026',900,1)")
        try transfer("new_release", "MPREb_new") {
            let r = try #require(try dbB.queryOne("SELECT title, artist_name, year, seen FROM new_releases WHERE id='MPREb_new'"))
            #expect(r[0].text == "RAM" && r[1].text == "Daft Punk" && r[2].text == "2026" && r[3].int == 1)
        }

        // 7. search_history
        let shA = SearchHistoryStore(db: dbA, clock: ManualClock())
        shA.record(query: "ambient electronic")
        try transfer("search_history", "ambient electronic") {
            let n = try dbB.queryOne("SELECT COUNT(*) FROM search_history WHERE query='ambient electronic'")?[0].int
            #expect(n == 1)
        }

        // 8. artwork_override (original + remote URL + custom photo ytp-custom://)
        let artA = ArtworkStore(db: dbA, clock: ManualClock())
        artA.setOverride(videoId: vid1, url: nil, source: ArtworkOverride.originalSource)
        artA.setOverride(videoId: vid2, url: "https://cover.example/a.jpg", source: "itunes")
        artA.setOverride(videoId: vid3, url: "ytp-custom://photo1.jpg", source: ArtworkOverride.photoSource)
        try transfer("artwork_override", vid1) {
            let r = try #require(try dbB.queryOne("SELECT url, source FROM artwork_overrides WHERE video_id=?1", [vid1]))
            #expect(r[0].text == nil && r[1].text == "original")
        }
        try transfer("artwork_override", vid2) {
            let r = try #require(try dbB.queryOne("SELECT url, source FROM artwork_overrides WHERE video_id=?1", [vid2]))
            #expect(r[0].text == "https://cover.example/a.jpg" && r[1].text == "itunes")
        }
        try transfer("artwork_override", vid3) {
            let r = try #require(try dbB.queryOne("SELECT url, source FROM artwork_overrides WHERE video_id=?1", [vid3]))
            let localCustom = try #require(r[0].text)
            #expect(localCustom.hasPrefix("ytp-custom://"))
            let fileName = String(localCustom.dropFirst("ytp-custom://".count))
            let bytes = try Data(contentsOf: dirB.appendingPathComponent("custom-art").appendingPathComponent(fileName))
            #expect(bytes == fakeJPEG)
        }

        // 9. scrobble_playlist (verify PlaylistManager can decode the applied blob)
        let sp = ScrobblePlaylist(id: "listenbrainz:uuid-1", serviceId: "listenbrainz", remoteId: "uuid-1",
                                  name: "Weekly Jams", creator: "lb", thumbnail: "https://img/lb.jpg",
                                  tracks: [T(vid1, "Track One", "Artist One")], syncedAt: 1000)
        let spBlob = String(decoding: try JSONEncoder().encode(sp), as: UTF8.self)
        try dbA.execute("INSERT INTO scrobble_playlists(id,service,remote_id,name,creator,thumbnail,count,data,synced_at,added_at) VALUES(?1,'listenbrainz','uuid-1','Weekly Jams','lb','https://img/lb.jpg',1,?2,1000,950)", [sp.id, spBlob])
        try transfer("scrobble_playlist", sp.id) {
            let r = try #require(try dbB.queryOne("SELECT service, name, count, data FROM scrobble_playlists WHERE id=?1", [sp.id]))
            #expect(r[0].text == "listenbrainz" && r[1].text == "Weekly Jams" && r[2].int == 1)
            let decoded = try JSONDecoder().decode(ScrobblePlaylist.self, from: Data((r[3].text ?? "").utf8))
            #expect(decoded.id == sp.id && decoded.tracks.map(\.videoId) == [vid1])
        }

        // 10. video_override
        try dbA.execute("INSERT INTO video_overrides(video_id,target_id,at) VALUES(?1,?2,1100)", [vid1, vid2])
        try transfer("video_override", vid1) {
            let t = try dbB.queryOne("SELECT target_id FROM video_overrides WHERE video_id=?1", [vid1])?[0].text
            #expect(t == vid2)
        }

        // 11. plex_match (manual only)
        try dbA.execute("INSERT INTO plex_matches(video_id,matched,rating_key,part_key,codec,title,artist,checked_at,manual,version) VALUES(?1,1,'rk9','/p/9','flac','One','Art',1200,1,3)", [vid1])
        try transfer("plex_match", vid1) {
            let r = try #require(try dbB.queryOne("SELECT rating_key, codec, manual, version FROM plex_matches WHERE video_id=?1", [vid1]))
            #expect(r[0].text == "rk9" && r[1].text == "flac" && r[2].int == 1 && r[3].int == 3)
        }

        // 12. source_match (manual only)
        try dbA.execute("INSERT INTO source_matches(source,video_id,matched,item_id,codec,title,artist,checked_at,manual,version) VALUES('jellyfin',?1,1,'item42','alac','One','Art',1300,1,1)", [vid1])
        try transfer("source_match", "jellyfin\u{1F}\(vid1)") {
            let r = try #require(try dbB.queryOne("SELECT item_id, codec, manual FROM source_matches WHERE source='jellyfin' AND video_id=?1", [vid1]))
            #expect(r[0].text == "item42" && r[1].text == "alac" && r[2].int == 1)
        }

        // 13. missing_audio
        try dbA.execute("INSERT INTO missing_audio(video_id,reason,at) VALUES(?1,'video unavailable',1400)", [vid3])
        try transfer("missing_audio", vid3) {
            let r = try dbB.queryOne("SELECT reason FROM missing_audio WHERE video_id=?1", [vid3])?[0].text
            #expect(r == "video unavailable")
        }

        // Now verify deletes for every entity!
        try transferDelete("pin", "playlist\u{1F}\(plUid)")
        try transferDelete("pin", "album\u{1F}MPREb_alb")
        #expect(try dbB.queryOne("SELECT COUNT(*) FROM pinned_items")?[0].int == 0)

        try transferDelete("playlist_folder", folderUid)
        #expect(try dbB.queryOne("SELECT COUNT(*) FROM playlist_folders")?[0].int == 0)
        #expect(try dbB.queryOne("SELECT folder_id FROM playlist_meta")?[0].int == nil)

        try transferDelete("playlist", plUid)
        #expect(try dbB.queryOne("SELECT COUNT(*) FROM playlists")?[0].int == 0)
        #expect(try dbB.queryOne("SELECT COUNT(*) FROM playlist_meta")?[0].int == 0)

        try transferDelete("content_filter", "hide\u{1F}\(vid1)")
        try transferDelete("content_filter", "dislike\u{1F}\(vid2)")
        try transferDelete("content_filter", "block_artist\u{1F}noise band")
        #expect(try dbB.queryOne("SELECT COUNT(*) FROM content_filters")?[0].int == 0)

        try transferDelete("followed_artist", "daft punk")
        #expect(try dbB.queryOne("SELECT COUNT(*) FROM followed_artists")?[0].int == 0)

        try transferDelete("new_release", "MPREb_new")
        #expect(try dbB.queryOne("SELECT COUNT(*) FROM new_releases")?[0].int == 0)

        try transferDelete("search_history", "ambient electronic")
        #expect(try dbB.queryOne("SELECT COUNT(*) FROM search_history")?[0].int == 0)

        try transferDelete("artwork_override", vid1)
        try transferDelete("artwork_override", vid2)
        try transferDelete("artwork_override", vid3)
        #expect(try dbB.queryOne("SELECT COUNT(*) FROM artwork_overrides")?[0].int == 0)

        try transferDelete("scrobble_playlist", sp.id)
        #expect(try dbB.queryOne("SELECT COUNT(*) FROM scrobble_playlists")?[0].int == 0)

        try transferDelete("video_override", vid1)
        #expect(try dbB.queryOne("SELECT COUNT(*) FROM video_overrides")?[0].int == 0)

        try transferDelete("plex_match", vid1)
        #expect(try dbB.queryOne("SELECT COUNT(*) FROM plex_matches")?[0].int == 0)

        try transferDelete("source_match", "jellyfin\u{1F}\(vid1)")
        #expect(try dbB.queryOne("SELECT COUNT(*) FROM source_matches")?[0].int == 0)

        try transferDelete("missing_audio", vid3)
        #expect(try dbB.queryOne("SELECT COUNT(*) FROM missing_audio")?[0].int == 0)
    }

    // MARK: - 3. Manual-only Plex & Source Match Triggers (Including Demotion)

    @Test func plexAndSourceMatchTriggersTrackManualOnlyAndEmitTombstoneOnDemote() throws {
        let store = try DataStore(url: nil)
        let db = store.db

        // Automatic matches (manual=0) produce no sync_index rows.
        try db.execute("INSERT INTO plex_matches(video_id,matched,checked_at,manual,version) VALUES(?1,1,100,0,1)", [vid1])
        try db.execute("INSERT INTO source_matches(source,video_id,matched,checked_at,manual,version) VALUES('jellyfin',?1,1,100,0,1)", [vid1])
        #expect(try db.queryOne("SELECT COUNT(*) FROM sync_index")?[0].int == 0)

        // Promoting to manual=1 creates pending rows.
        try db.execute("UPDATE plex_matches SET manual=1, rating_key='rk1' WHERE video_id=?1", [vid1])
        try db.execute("UPDATE source_matches SET manual=1, item_id='jf1' WHERE source='jellyfin' AND video_id=?1", [vid1])
        #expect(try db.queryOne("SELECT deleted FROM sync_index WHERE entity='plex_match' AND key=?1", [vid1])?[0].int == 0)
        #expect(try db.queryOne("SELECT deleted FROM sync_index WHERE entity='source_match' AND key=?1", ["jellyfin\u{1F}\(vid1)"])?[0].int == 0)

        // Demoting manual=1 -> manual=0 creates deleted=1 tombstones.
        try db.execute("UPDATE plex_matches SET manual=0 WHERE video_id=?1", [vid1])
        try db.execute("UPDATE source_matches SET manual=0 WHERE source='jellyfin' AND video_id=?1", [vid1])
        #expect(try db.queryOne("SELECT deleted FROM sync_index WHERE entity='plex_match' AND key=?1", [vid1])?[0].int == 1)
        #expect(try db.queryOne("SELECT deleted FROM sync_index WHERE entity='source_match' AND key=?1", ["jellyfin\u{1F}\(vid1)"])?[0].int == 1)
    }

    // MARK: - 4. Two-Device Sync of Folders + Playlists + Pins (Even Out-of-Order Seq) + Extended Settings

    @Test func twoDevicesSyncFoldersPlaylistsPinsFiltersAndAllExtendedSettings() async throws {
        let server = try FakeSyncServer()
        let a = try Device(server: server, seed: 1)
        let b = try Device(server: server, seed: 2)

        // Create playlist & folder on A, assign folder + description, pin playlist, then rename folder so folder has HIGHER seq than playlist!
        let pl = try await a.h.services.playlists.create(name: "Roadtrip", tracks: [T(vid1, "Song 1", "Art 1")])
        let folder = try a.h.services.playlistOrg.createFolder(name: "Travel")
        a.h.services.playlistOrg.updateMeta(playlistId: pl.id, description: "Highway jams", customCoverPath: nil, folderId: folder.id)
        _ = a.h.services.playlistOrg.togglePin(PinnedItem(kind: .playlist, itemId: String(pl.id), title: "Roadtrip", pinnedAt: 500))
        try a.h.services.playlistOrg.renameFolder(id: folder.id, name: "Trips")

        // Also add content filter, followed artist, search history, artwork override, video override, missing audio, and new settings.
        a.h.services.contentFilters.blockArtist("Nickelback")
        a.h.services.followedArtists.follow(name: "Justice", artistId: "UCj")
        a.h.services.searchHistory.record(query: "french house")
        a.h.services.artwork.setOverride(for: vid1, url: "https://art.example/1.jpg", source: "deezer")
        a.db.exec("INSERT INTO video_overrides(video_id,target_id,at) VALUES(?1,?2,500)", [vid1, vid2])
        a.h.services.missing.mark(vid3, reason: "unavailable")
        ArtworkSources.save([ArtworkSourcePref(id: .deezer, on: true), ArtworkSourcePref(id: .youtube, on: true)], a.kv)
        a.h.services.scrobble.setEnabled("listenbrainz", true)
        a.h.services.scrobble.setSyncMode("librefm", .both)
        a.h.services.scrobble.setPlaylistsEnabled("custom", false)

        // Sync A -> Server -> B
        await a.syncNow()
        await b.syncNow()

        // Verify folder resolved cleanly on B on the very first sync!
        let bFolders = b.h.services.playlistOrg.folders()
        #expect(bFolders.map(\.name) == ["Trips"])
        let bPlaylists = try await b.h.services.playlists.list()
        #expect(bPlaylists.map(\.name) == ["Roadtrip"])
        let bPlId = try #require(bPlaylists.first?.id)
        let bMeta = b.h.services.playlistOrg.meta(for: bPlId)
        #expect(bMeta.folderId == bFolders.first?.id)
        #expect(bMeta.description == "Highway jams")
        #expect(b.h.services.playlistOrg.isPinned(kind: .playlist, itemId: String(bPlId)))

        // Verify all other entities arrived on B.
        #expect(b.h.services.contentFilters.isArtistBlocked("Nickelback"))
        #expect(b.h.services.followedArtists.isFollowing(name: "Justice"))
        #expect(b.h.services.searchHistory.recent().map(\.query) == ["french house"])
        #expect(b.h.services.artwork.override(for: vid1)?.url == "https://art.example/1.jpg")
        #expect(try b.db.queryOne("SELECT target_id FROM video_overrides WHERE video_id=?1", [vid1])?[0].text == vid2)
        #expect(try b.db.queryOne("SELECT reason FROM missing_audio WHERE video_id=?1", [vid3])?[0].text == "unavailable")

        // Verify new settings arrived on B.
        #expect(b.kv.string(ArtworkSources.settingsKey) == a.kv.string(ArtworkSources.settingsKey))
        #expect(b.kv.string(SettingsKey.scrobbleTargetEnabled("listenbrainz")) == "1")
        #expect(b.kv.string(SettingsKey.scrobbleSyncMode("librefm")) == "both")
        #expect(b.kv.string(SettingsKey.scrobblePlaylistsEnabled("custom")) == "0")
        #expect(b.pending() == 0)
    }

    // MARK: - 5. Extended Credential Sync (ListenBrainz, Libre.fm, Custom Scrobble)

    @Test func extendedScrobbleCredentialsSyncBothWaysIntoKeychainOnly() async throws {
        let server = try FakeSyncServer(token: "tok")
        server.credentialsStore["listenbrainz"] = ["token": "LB_SECRET_TOK", "username": "lb_alice"]
        server.credentialsStore["librefm"] = ["sessionKey": "LF_SECRET_SK", "username": "lf_alice"]
        // Server lacks customScrobble; phone will seed it.

        let d = try Device(server: server, url: "https://nas.example.com", token: "tok")
        d.kv.set(SettingsKey.customScrobbleURL, "https://maloja.home.arpa")
        d.h.secrets.setSecret(SecretKey.customScrobbleToken, "CUSTOM_SECRET_TOK")
        d.kv.set(SettingsKey.customScrobbleUsername, "custom_bob")

        let st = await d.syncNow()
        #expect(st.credentials == .ok)

        // Adopted from server -> Keychain + non-secret username settings.
        #expect(d.h.secrets.secret(SecretKey.listenbrainzToken) == "LB_SECRET_TOK")
        #expect(d.kv.string(SettingsKey.listenbrainzUsername) == "lb_alice")
        #expect(d.h.secrets.secret(SecretKey.librefmSessionKey) == "LF_SECRET_SK")
        #expect(d.kv.string(SettingsKey.librefmUsername) == "lf_alice")

        // Seeded from phone -> server.
        #expect(server.credentialsStore["customScrobble"]?["url"]?.stringValue == "https://maloja.home.arpa")
        #expect(server.credentialsStore["customScrobble"]?["token"]?.stringValue == "CUSTOM_SECRET_TOK")
        #expect(server.credentialsStore["customScrobble"]?["username"]?.stringValue == "custom_bob")

        // Fingerprints stored for all three; zero secrets in SQLite.
        #expect(d.kv.string(SettingsKey.syncCredFingerprint("listenbrainz"))?.count == 64)
        #expect(d.kv.string(SettingsKey.syncCredFingerprint("librefm"))?.count == 64)
        #expect(d.kv.string(SettingsKey.syncCredFingerprint("customScrobble"))?.count == 64)
        for secret in ["LB_SECRET_TOK", "LF_SECRET_SK", "CUSTOM_SECRET_TOK"] {
            let hits = try d.db.query("SELECT key FROM settings WHERE value LIKE ?1", ["%\(secret)%"]).compactMap { $0[0].text }
            #expect(hits.isEmpty, "\(secret) leaked into \(hits)")
        }

        // Second phone adopts customScrobble from server too.
        let d2 = try Device(server: server, url: "https://nas.example.com", token: "tok", seed: 9)
        #expect(await d2.syncNow().credentials == .ok)
        #expect(d2.kv.string(SettingsKey.customScrobbleURL) == "https://maloja.home.arpa")
        #expect(d2.h.secrets.secret(SecretKey.customScrobbleToken) == "CUSTOM_SECRET_TOK")
        #expect(d2.kv.string(SettingsKey.customScrobbleUsername) == "custom_bob")

        // 3-way fingerprint rule: disconnecting listenbrainz on d stays disconnected while server block is unchanged.
        d.h.secrets.setSecret(SecretKey.listenbrainzToken, nil)
        await d.syncNow()
        #expect(d.h.secrets.secret(SecretKey.listenbrainzToken) == nil)
        // Updating token on server changes fingerprint -> re-adopted.
        server.credentialsStore["listenbrainz"] = ["token": "LB_SECRET_TOK_2", "username": "lb_alice"]
        await d.syncNow()
        #expect(d.h.secrets.secret(SecretKey.listenbrainzToken) == "LB_SECRET_TOK_2")
    }

    // MARK: - 6. Validation Rejects Malformed Extended Entities

    @Test func validationRejectsInvalidExtendedEntities() {
        #expect(EntityCodec.validate(SyncChange(entity: "playlist_folder", key: "bad", deleted: false, changedAt: 1,
                                                data: ["uid": "bad", "name": "X", "position": 0, "createdAt": 1])) != nil)
        #expect(EntityCodec.validate(SyncChange(entity: "content_filter", key: "hidden_track\u{1F}\(vid1)", deleted: false, changedAt: 1,
                                                data: ["kind": "hidden_track", "target": .string(vid1), "label": "X", "createdAt": 1])) != nil)
        #expect(EntityCodec.validate(SyncChange(entity: "artwork_override", key: vid1, deleted: false, changedAt: 1,
                                                data: ["videoId": .string(vid1), "mode": "custom", "url": .null, "source": "custom", "updatedAt": 1])) != nil)
        #expect(EntityCodec.validate(SyncChange(entity: "video_override", key: vid1, deleted: false, changedAt: 1,
                                                data: ["videoId": .string(vid1), "targetId": "bad id!", "at": 1])) != nil)
        #expect(EntityCodec.validate(SyncChange(entity: "source_match", key: "jellyfin\u{1F}bad id!", deleted: true, changedAt: 1)) != nil)
    }
}
