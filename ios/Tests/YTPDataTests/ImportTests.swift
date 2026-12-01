import Foundation
import Testing
import YTPCore
@testable import YTPData

@Suite struct TextImportTests {
    @Test func exportifyRowAndLines() throws {
        let csv = "Track URI,Track Name,Artist Name(s),Album Name,Duration (ms)\nspotify:track:1,Get Lucky,\"Daft Punk;Pharrell Williams\",RAM,248000\n"
        let items = try ImportParsers.parseText(csv)
        #expect(items.count == 1 && items[0].artist == "Daft Punk, Pharrell Williams" && items[0].duration == 248)
        #expect(items[0].providerId == "spotify:track:1" && items[0].album == "RAM")
        let lines = try ImportParsers.parseText("Daft Punk - Get Lucky\n\nEminem – Lose Yourself\nno separator")
        #expect(lines.count == 2 && lines[1].title == "Lose Yourself" && lines[0].providerId == "daft punk|get lucky")
    }

    @Test func csvVariants() throws {
        // TuneMyMusic style, quoted commas and doubled quotes, CRLF, BOM, length m:ss
        let csv = "\u{feff}Title,Artist,Album,Length\r\n\"Hello, World\",\"Band \"\"X\"\"\",Rec,3:45\r\n\r\nSecond,Other,,200\r\n"
        let items = try ImportParsers.parseText(csv)
        #expect(items.count == 2)
        #expect(items[0].title == "Hello, World" && items[0].artist == "Band \"X\"" && items[0].duration == 225)
        #expect(items[1].duration == 200 && items[1].album == nil)
        // Soundiiz style headers
        let s = try ImportParsers.parseText("Track name,Artist name,Album name\nA,B,C\n")
        #expect(s.first?.title == "A")
        #expect(throws: YTPError.badRequest("no artist column in CSV")) { _ = try ImportParsers.parseText("Title,Foo\nx,y") }
        #expect(throws: YTPError.badRequest("no title column in CSV")) { _ = try ImportParsers.parseText("Artist,Foo,Bar track\nx,y") }
    }

    @Test func csvParserEdgeCases() {
        #expect(CSV.parse("a,b\n1,2") == [["a", "b"], ["1", "2"]])
        #expect(CSV.parse("a,\n,b\n") == [["a", ""], ["", "b"]])
        #expect(CSV.parse("\"multi\nline\",x") == [["multi\nline", "x"]])
        #expect(CSV.parse("\n\n") == [])
        #expect(CSV.parseDuration("1:02:03") == 3723 && CSV.parseDuration("abc") == nil && CSV.parseDuration("248") == 248)
    }
}

@Suite struct FileImportTests {
    @Test func jsonWithYouTubeIds() throws {
        let j = #"{"version":2,"library":{"songs":[{"id":"dQw4w9WgXcQ","title":"Never Gonna Give You Up","artist":{"name":"Rick Astley"},"thumbnailURL":"https://i.ytimg.com/x.jpg","duration":213},{"title":"Get Lucky","artists":["Daft Punk","Pharrell Williams"],"url":"https://music.youtube.com/watch?v=5NV6Rdv1a3I&feature=share"}],"playlists":[{"name":"Mix","songs":[{"videoId":"dQw4w9WgXcQ","title":"Never Gonna Give You Up","artist":"Rick Astley"}]}]}}"#
        let items = try ImportParsers.parseFile(Data(j.utf8), filename: "library.demus")
        #expect(items.count == 2)
        #expect(items[0].videoId == "dQw4w9WgXcQ" && items[0].artist == "Rick Astley")
        #expect(items[1].videoId == "5NV6Rdv1a3I" && items[1].artist == "Daft Punk, Pharrell Williams")
    }

    @Test func jsonLinesAndMilliseconds() throws {
        let jl = "{\"songName\":\"A\",\"artistName\":\"X - Topic\",\"durationMs\":200000}\n{\"trackTitle\":\"B\",\"performer\":\"Y\"}\nnot json\n"
        let items = try ImportParsers.parseFile(Data(jl.utf8), filename: "x.jsonl")
        #expect(items.count == 2 && items[0].artist == "X" && items[0].duration == 200)
    }

    @Test func embeddedJSONStringAndContainersSkipped() throws {
        let inner = #"[{"title":"Numb","artist":"Linkin Park"}]"#
        let outer = JSONValue.object(["blob": .string(inner)]).encoded()
        #expect(try ImportParsers.parseFile(outer, filename: "x.json").first?.title == "Numb")
        // A playlist (title + list of objects) isn't itself a track.
        let pl = #"{"title":"My Mix","tracks":[{"title":"A","artist":"B"},{"title":"C","artist":"D"}]}"#
        #expect(try ImportParsers.parseFile(Data(pl.utf8), filename: "x.json").map(\.title) == ["A", "C"])
    }

    @Test func titleWithDashSplit() throws {
        let items = try ImportParsers.parseFile(Data(#"[{"title":"Linkin Park - Numb","videoId":"kXYiU_JCYtU"}]"#.utf8), filename: "x.json")
        #expect(items[0].artist == "Linkin Park" && items[0].title == "Numb" && items[0].videoId == "kXYiU_JCYtU")
        #expect(throws: YTPError.self) { _ = try ImportParsers.parseFile(Data(#"[{"title":"Only A Title"}]"#.utf8), filename: "x.json") }
    }

    @Test func binaryPlistKeyedArchive() throws {
        let objects: [PlistNode] = [
            .string("$null"),
            .dict([("NS.objects", .array([.uid(3)]))]),
            .string("unused"),
            .dict([("title", .uid(4)), ("artist", .uid(5)), ("videoId", .uid(6))]),
            .string("Numb"), .string("Linkin Park"), .string("kXYiU_JCYtU"),
        ]
        let root = PlistNode.dict([("$archiver", .string("NSKeyedArchiver")), ("$objects", .array(objects)), ("$top", .dict([("root", .uid(1))]))])
        let bytes = buildBinaryPlist(root)
        let json = try PlistReader.toJSON(bytes)
        #expect(json["$objects"]?.arrayValue?.count == 7)
        #expect(json.at("$top", "root", "$uid")?.intValue == 1)    // UIDs survive
        let items = try ImportParsers.parseFile(Data(bytes), filename: "export.demus")
        #expect(items.count == 1 && items[0].title == "Numb" && items[0].artist == "Linkin Park" && items[0].videoId == "kXYiU_JCYtU")
    }

    @Test func xmlPlist() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict><key>songs</key><array>
          <dict><key>title</key><string>Tom &amp; Jerry</string><key>artist</key><string>Cartoon</string><key>lengthSeconds</key><integer>120</integer><key>explicit</key><true/></dict>
        </array></dict></plist>
        """
        let items = try ImportParsers.parseFile(Data(xml.utf8), filename: "x.plist")
        #expect(items.count == 1 && items[0].title == "Tom & Jerry" && items[0].duration == 120)
        let archive = """
        <plist version="1.0"><dict><key>$archiver</key><string>NSKeyedArchiver</string><key>$objects</key><array><string>$null</string>
        <dict><key>title</key><dict><key>CF$UID</key><integer>2</integer></dict><key>artist</key><dict><key>CF$UID</key><integer>3</integer></dict></dict>
        <string>Faint</string><string>Linkin Park</string></array><key>$top</key><dict><key>root</key><dict><key>CF$UID</key><integer>1</integer></dict></dict></dict></plist>
        """
        #expect(try ImportParsers.parseFile(Data(archive.utf8), filename: "x.plist").first?.title == "Faint")
    }

    @Test func inflateAndGzip() throws {
        let raw = Array(Data(base64Encoded: deflatedJSONBase64)!)
        let out = try Inflate.inflate(raw)
        #expect(out.count == 96 && String(decoding: out.prefix(8), as: UTF8.self) == "[{\"songN")
        let g = try Inflate.gunzip(Array(Data(base64Encoded: gzippedJSONBase64)!))
        #expect(g == out)
        let items = try ImportParsers.parseFile(Data(base64Encoded: gzippedJSONBase64)!, filename: "lib.json.gz")
        #expect(items.map(\.title) == ["Numb", "Faint"])
        #expect(throws: YTPError.self) { _ = try Inflate.inflate([0xFF, 0xFF, 0xFF]) }
    }

    @Test func zippedJSONAndM3U() throws {
        let m3u = Array("#EXTM3U\n#EXTINF:187,Linkin Park - Numb\nhttps://youtu.be/kXYiU_JCYtU\n#EXTINF:200,Daft Punk - One More Time\n/music/one.mp3\n".utf8)
        let deflated = Array(Data(base64Encoded: deflatedJSONBase64)!)
        let zip = buildZip([
            (name: "__MACOSX/junk.json", method: 0, bytes: Array(#"[{"title":"Junk","artist":"Junk"}]"#.utf8), size: 33),
            (name: "data/library.json", method: 8, bytes: deflated, size: 96),
            (name: "list.m3u", method: 0, bytes: m3u, size: m3u.count),
        ])
        let entries = try Zip.entries(zip)
        #expect(entries.map(\.name) == ["__MACOSX/junk.json", "data/library.json", "list.m3u"])
        let items = try ImportParsers.parseFile(Data(zip), filename: "backup.zip")
        #expect(items.map(\.title) == ["Numb", "Faint", "Numb", "One More Time"])
        #expect(items[2].videoId == "kXYiU_JCYtU" && items[2].duration == 187)
    }

    @Test func m3uDetails() throws {
        let m3u = "#EXTM3U\n#EXTINF:-1,\n/music/Artist%20X%20-%20Song%20Y.mp3\nhttps://www.youtube.com/watch?v=dQw4w9WgXcQ\n"
        let items = try ImportParsers.parseFile(Data(m3u.utf8), filename: "a.m3u8")
        #expect(items[0].artist == "Artist X" && items[0].title == "Song Y" && items[0].duration == nil)
        #expect(items[1].videoId == "dQw4w9WgXcQ")
    }

    @Test func sqliteCoreData() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ytp-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("x.sqlite")
        do {
            let db = try SQLiteDatabase(path: path.path)
            try db.executeScript("PRAGMA journal_mode=DELETE; CREATE TABLE ZSONG (Z_PK INTEGER, ZTITLE TEXT, ZARTIST TEXT, ZVIDEOID TEXT); INSERT INTO ZSONG VALUES (1,'Numb','Linkin Park','kXYiU_JCYtU');")
        }
        let items = try ImportParsers.parseFile(try Data(contentsOf: path), filename: "Demus.sqlite")
        #expect(items.count == 1 && items[0].videoId == "kXYiU_JCYtU" && items[0].title == "Numb")
    }

    @Test func youtubeLinkLists() throws {
        let links = "https://youtu.be/kXYiU_JCYtU\nhttps://music.youtube.com/watch?v=dQw4w9WgXcQ&list=x\nhttps://youtube.com/shorts/5NV6Rdv1a3I\n"
        let items = try ImportParsers.parseFile(Data(links.utf8), filename: "links.txt")
        #expect(items.map(\.videoId) == ["kXYiU_JCYtU", "dQw4w9WgXcQ", "5NV6Rdv1a3I"] && items[0].title == "")
        // Mostly prose with one link is "Artist - Title" text, not a link list
        let mixed = "Daft Punk - Get Lucky\nEminem - Lose Yourself\nSome - Other\nhttps://youtu.be/kXYiU_JCYtU\n"
        #expect(try ImportParsers.parseFile(Data(mixed.utf8), filename: "m.txt").count == 3)
    }

    @Test func nothingFoundMessageAndDedupe() throws {
        #expect(throws: YTPError.badRequest("No tracks found in empty.txt. Supported: Demus exports, JSON, plist, SQLite, zip, M3U, CSV, or 'Artist - Title' lines.")) {
            _ = try ImportParsers.parseFile(Data(), filename: "empty.txt")
        }
        let dup = #"[{"title":"A","artist":"B"},{"title":"a","artist":"b"}]"#
        #expect(try ImportParsers.parseFile(Data(dup.utf8), filename: "d.json").count == 1)
    }
}

@Suite struct ImportJobTests {
    @Test func deezerPagingAndUserIds() async throws {
        #expect(Deezer.userID("https://www.deezer.com/en/profile/12345?x=1") == "12345")
        #expect(Deezer.userID(" 2529 ") == "2529")
        let h = try Harness()
        h.http.handler = { req in
            if req.url.absoluteString.contains("index=1") {
                return FakeHTTP.json(#"{"data":[{"id":3,"title":"C","artist":{"name":"Z"},"album":{"title":"AL"},"duration":100}]}"#)
            }
            #expect(req.url.absoluteString.contains("access_token=tok") || !req.url.absoluteString.contains("access_token"))
            return FakeHTTP.json(#"{"data":[{"id":1,"title":"A","artist":{"name":"X"},"album":{"title":"AL"},"duration":200},{"id":2,"title":"B","artist":{"name":"Y"}}],"next":"https://api.deezer.com/user/9/tracks?limit=100&index=1"}"#)
        }
        let items = try await Deezer.favorites(http: h.http, userId: "9", token: "tok")
        #expect(items.map(\.providerId) == ["1", "2", "3"] && items[0].album == "AL" && items[0].duration == 200)
        h.http.handler = { _ in FakeHTTP.json(#"{"error":{"type":"DataException","message":"no data","code":800}}"#) }
        await #expect(throws: YTPError.unavailable("deezer: no data")) { _ = try await Deezer.favorites(http: h.http, userId: "9", token: nil) }
        await #expect(throws: YTPError.badRequest("Deezer user id required")) { _ = try await h.services.imports.importDeezer(userId: "https://www.deezer.com/", accessToken: nil) }
    }

    @Test func jobRunnerMatchesAndNotes() async throws {
        let h = try Harness()
        h.youtube.songs["Daft Punk Get Lucky"] = [T("aaaaaaaaaaa", "Get Lucky", "Daft Punk", duration: 248)]
        let csv = "Track Name,Artist Name(s),Duration (ms)\nGet Lucky,Daft Punk,248000\nUnknown Song,Nobody,1000\n"
        let id = try await h.services.imports.importText(csv, provider: "file", lazy: false)
        await h.services.imports.waitForJobs()
        let job = try #require(await h.services.imports.jobs().first)
        #expect(job.id == id && job.status == .done && job.total == 2 && job.done == 2 && job.matched == 1 && job.finishedAt != nil)
        let rows = try await h.services.library.liked(LikedFilter())
        #expect(rows.map(\.status).sorted { $0.rawValue < $1.rawValue } == [.matched, .unmatched])
        #expect(try h.services.store.db.queryOne("SELECT COUNT(*) FROM import_pending")?[0].int == 0)
        // negative result is cached 7 days: no new searches for the unknown song
        let before = h.youtube.songQueries.count
        _ = try await h.services.imports.importText(csv, provider: "file2", lazy: false)
        await h.services.imports.waitForJobs()
        #expect(h.youtube.songQueries.count == before)
    }

    @Test func lazyImportCreatesDeferredSongs() async throws {
        let h = try Harness()
        _ = try await h.services.imports.importText("Daft Punk - Get Lucky\nEminem - Lose Yourself\n", provider: "file", lazy: true)
        await h.services.imports.waitForJobs()
        let job = try #require(await h.services.imports.jobs().first)
        #expect(job.note == "2 songs are matched when they first play" && job.matched == 0)
        let rows = try await h.services.library.liked(LikedFilter())
        #expect(rows.allSatisfy { $0.status == .deferred && MediaID.isSongId($0.track?.videoId ?? "") })
        #expect(h.youtube.songQueries.isEmpty)
        // a full import resolves what the quick one deferred
        h.youtube.songs["Daft Punk Get Lucky"] = [T("aaaaaaaaaaa", "Get Lucky", "Daft Punk")]
        _ = try await h.services.imports.importText("Daft Punk - Get Lucky\n", provider: "file", lazy: false)
        await h.services.imports.waitForJobs()
        let after = try await h.services.library.liked(LikedFilter())
        #expect(after.first { $0.title == "Get Lucky" }?.track?.videoId == "aaaaaaaaaaa")
    }

    @Test func videoIdItemsUseExportMetadata() async throws {
        let h = try Harness()
        let json = #"[{"videoId":"kXYiU_JCYtU","title":"Numb","artist":"Linkin Park"}]"#
        _ = try await h.services.imports.importFile(Data(json.utf8), name: "x.json", provider: "demus", lazy: false)
        await h.services.imports.waitForJobs()
        let t = try #require(h.services.store.tracks.track("kXYiU_JCYtU"))
        #expect(t.title == "Numb" && t.thumbnail == "https://i.ytimg.com/vi/kXYiU_JCYtU/hqdefault.jpg")
        #expect(h.youtube.songQueries.isEmpty)
        // missing metadata: asks YouTube
        h.youtube.info["dQw4w9WgXcQ"] = T("dQw4w9WgXcQ", "Never", "Rick")
        _ = try await h.services.imports.importFile(Data("https://youtu.be/dQw4w9WgXcQ\n".utf8), name: "l.txt", provider: "file", lazy: false)
        await h.services.imports.waitForJobs()
        #expect(h.services.store.tracks.track("dQw4w9WgXcQ")?.title == "Never")
    }

    @Test func youtubeMusicImportAndErrors() async throws {
        let h = try Harness()
        h.auth.current = .signedOut
        await #expect(throws: YTPError.notConfigured("Add your YouTube Music cookie in Settings first")) { _ = try await h.services.imports.importYouTubeMusic() }
        h.auth.current = YouTubeAuthState(authenticated: true, activeNow: true)
        h.youtube.liked = [Track(videoId: "aaaaaaaaaaa", title: "L1", artist: "A"), Track(videoId: "bbbbbbbbbbb", title: "L2", artist: "B")]
        _ = try await h.services.imports.importYouTubeMusic()
        await h.services.imports.waitForJobs()
        #expect(await h.services.library.likedIDs() == ["aaaaaaaaaaa", "bbbbbbbbbbb"])
        try h.setSources([(.plex, true), (.youtube, false), (.jellyfin, true), (.local, true)])
        await #expect(throws: YTPError.notConfigured("YouTube is turned off in Settings → Audio sources")) { _ = try await h.services.imports.importYouTubeMusic() }
    }

    @Test func rematchRetriesUnmatchedAndKeepsManual() async throws {
        let h = try Harness()
        let db = h.services.store.db
        try db.execute("INSERT INTO liked(provider,provider_id,title,artist,status,added_at) VALUES('file','1','Get Lucky','Daft Punk','unmatched',1),('file','2','Hand','Picked','manual',2)")
        try db.execute("UPDATE liked SET video_id='manualmanual' WHERE provider_id='2'")
        try db.execute("INSERT INTO lookup_cache(key,video_id,created_at) VALUES('daft punk|get lucky',NULL,?1)", [h.clock.unixNow()])
        h.youtube.songs["Daft Punk Get Lucky"] = [T("aaaaaaaaaaa", "Get Lucky", "Daft Punk")]
        _ = try await h.services.imports.rematch()
        await h.services.imports.waitForJobs()
        let rows = try await h.services.library.liked(LikedFilter())
        #expect(rows.first { $0.title == "Get Lucky" }?.status == .matched)       // force ignores the cached negative
        #expect(rows.first { $0.title == "Hand" }?.status == .manual)
        #expect(await h.services.imports.jobs().first?.provider == "rematch")
    }

    @Test func interruptedJobsFail() async throws {
        let h = try Harness()
        try h.services.store.db.execute("INSERT INTO import_jobs(provider,status,started_at) VALUES('file','running',1)")
        await h.services.imports.failInterruptedJobs()
        let job = try #require(await h.services.imports.jobs().first)
        #expect(job.status == .failed && job.error == "app was closed")
    }

    @Test func failedFetchMarksJobFailed() async throws {
        let h = try Harness()
        h.http.handler = { _ in FakeHTTP.json("{}", status: 500) }
        _ = try await h.services.imports.importDeezer(userId: "5", accessToken: nil)
        await h.services.imports.waitForJobs()
        let job = try #require(await h.services.imports.jobs().first)
        #expect(job.status == .failed && job.error != nil && h.services.settings.deezerUserId() == "5")
    }
}
