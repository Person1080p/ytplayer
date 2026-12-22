import Foundation
import Testing
import YTPCore
@testable import YTPData

@Suite struct SpotifyTests {
    func song(_ n: Int) -> Track { Track(videoId: "spotify_" + String(format: "%022d", n), title: "song \(n)", artist: "x") }
    func playlist(_ tracks: [Track], _ source: SpotifyPlaylist.Origin) -> SpotifyPlaylist { SpotifyPlaylist(id: "p", name: "P", tracks: tracks, source: source, exportAt: 1_700_000_000) }

    @Test func linkParsing() {
        let id = "2hEhPObtDi7z32POi9jr0S"
        #expect(Spotify.playlistID("https://open.spotify.com/playlist/\(id)?si=qP5QMJnKR-2FmTwhwr9LJw") == id)
        #expect(Spotify.playlistID("https://open.spotify.com/intl-de/playlist/\(id)") == id)
        #expect(Spotify.playlistID("https://open.spotify.com/embed/playlist/\(id)") == id)
        #expect(Spotify.playlistID("spotify:playlist:\(id)") == id && Spotify.playlistID(id) == id)
        #expect(Spotify.playlistID("https://open.spotify.com/album/\(id)") == nil && Spotify.playlistID("hello") == nil)
        #expect(Spotify.trackID("spotify_3OYqNt713cxVT3R0idEfZp") == "3OYqNt713cxVT3R0idEfZp" && Spotify.trackID("spotify_short") == nil)
    }

    @Test func exportifyCSV() throws {
        let csv = "\u{feff}\"Track URI\",\"Track Name\",\"Artist URI(s)\",\"Artist Name(s)\",\"Album Name\",\"Album Image URL\",\"Track Duration (ms)\"\n\"spotify:track:3OYqNt713cxVT3R0idEfZp\",\"V Limo\",\"x\",\"Bill Kiley\",\"Cyberpunk\",\"https://i.scdn.co/image/abc\",\"102933\"\n\"spotify:local:Someone:Local:Song:200\",\"Local Song\",\"\",\"Someone\",\"\",\"\",\"200000\"\n\"spotify:track:6NfXJzeyMsV48pM6zegv0s\",\"Constant Sorrow\",\"a\",\"The Soggy Bottom Boys,Dan Tyminski\",\"O Brother\",\"\",\"256000\"\n\"spotify:track:3OYqNt713cxVT3R0idEfZp\",\"V Limo\",\"\",\"Bill Kiley\",\"\",\"\",\"102933\"\n"
        let t = try Spotify.parseExportify(csv)
        #expect(t.count == 2 && t[0].videoId == "spotify_3OYqNt713cxVT3R0idEfZp" && t[0].duration == 103)
        #expect(t[0].thumbnail == "https://i.scdn.co/image/abc" && t[1].artist == "The Soggy Bottom Boys,Dan Tyminski" && t[1].thumbnail == nil)
        #expect(throws: YTPError.self) { _ = try Spotify.parseExportify("Title,Artist\nA,B\n") }
    }

    @Test func chosicStyleCSV() throws {
        let csv = "#,Song,Artist,Popularity,Album,Time,Added At,Spotify Track Id,Spotify Track Img\n1,V Limo,Bill Kiley,40,Cyberpunk,1:43,2024,3OYqNt713cxVT3R0idEfZp,https://i.scdn.co/image/abc\n2,Chinatown,Bill Kiley,38,Cyberpunk,6:02,2024,4pfwYNLVhn9NVHQ9yew18M,\n"
        let t = try Spotify.parseExportify(csv)
        #expect(t.count == 2 && t[0].duration == 103 && t[1].duration == 362)
        let links = "Name,Performer,Where\nChinatown,Bill Kiley,https://open.spotify.com/track/4pfwYNLVhn9NVHQ9yew18M?si=x\n"
        #expect(try Spotify.parseExportify(links)[0].videoId == "spotify_4pfwYNLVhn9NVHQ9yew18M")
        #expect(throws: YTPError.self) { _ = try Spotify.parseExportify("date,amount\n2026-01-01,5\n") }
    }

    @Test func exportMerge() {
        let old = playlist((0..<150).map(song), .export)
        let fresh = playlist((0..<101).filter { $0 != 3 }.map(song), .embed)
        let m = Spotify.mergeExport(fresh: fresh, old: old, now: 1_700_000_000)
        #expect(m.source == .export && m.tracks.count == 149 && Set(m.tracks.map(\.videoId)).count == 149)
        #expect(!m.tracks.contains { $0.videoId == song(3).videoId } && m.tracks.last?.videoId == song(149).videoId && m.note != nil)
        let old2 = playlist((0..<130).filter { $0 != 3 }.map(song), .export)
        let m2 = Spotify.mergeExport(fresh: playlist((0..<100).map(song), .embed), old: old2, now: 1_700_000_000)
        #expect(m2.tracks.count == 130 && m2.tracks[100].videoId == song(100).videoId)
        let m3 = Spotify.mergeExport(fresh: playlist((0..<50).map(song), .embed), old: old2, now: 1_700_000_000)
        #expect(m3.tracks.count == 50 && m3.source == .embed)
    }

    static let html = #"<html><script id="__NEXT_DATA__" type="application/json">{"props":{"pageProps":{"state":{"data":{"entity":{"name":"My List","subtitle":"owner","coverArt":{"sources":[{"url":"https://img/small","width":64},{"url":"https://img/big","width":640}]},"trackList":[{"uri":"spotify:track:3OYqNt713cxVT3R0idEfZp","title":"V Limo","subtitle":"Bill Kiley","duration":102933},{"uri":"spotify:episode:xyz","title":"Pod","subtitle":"x"}]}}}}}}</script></html>"#

    @Test func embedFixtureAndService() async throws {
        let p = try Spotify.parseEmbed(html: Self.html, id: "2hEhPObtDi7z32POi9jr0S", now: 5)
        #expect(p.name == "My List" && p.owner == "owner" && p.thumbnail == "https://img/big" && p.tracks.count == 1)
        #expect(p.tracks[0].artist == "Bill Kiley" && p.tracks[0].duration == 102 && p.tracks[0].thumbnail == "https://img/big" && p.note == nil)
        let h = try Harness()
        h.http.handler = { req in
            if req.url.absoluteString.contains("oembed") { return FakeHTTP.json(#"{"thumbnail_url":"https://art/track"}"#) }
            return HTTPResponse(status: 200, body: Data(Self.html.utf8))
        }
        await #expect(throws: YTPError.badRequest("That isn't a Spotify playlist link (open.spotify.com/playlist/...)")) { _ = try await h.services.playlists.importSpotify(url: "nope") }
        let imported = try await h.services.playlists.importSpotify(url: "https://open.spotify.com/playlist/2hEhPObtDi7z32POi9jr0S")
        #expect(imported.tracks.count == 1 && h.http.requests.last?.headers["user-agent"]?.contains("Firefox") == true)
        let sum = try await h.services.playlists.spotifyPlaylists()
        #expect(sum.count == 1 && sum[0].count == 1)
        // fresh within an hour: no new request
        let n = h.http.requests.count
        _ = try await h.services.playlists.spotifyPlaylist(id: imported.id, refresh: false)
        #expect(h.http.requests.count == n)
        // an export must share a song
        await #expect(throws: YTPError.self) { _ = try await h.services.playlists.applySpotifyExport(id: imported.id, csv: "Track URI,Track Name\nspotify:track:4pfwYNLVhn9NVHQ9yew18M,Other\n") }
        let exp = try await h.services.playlists.applySpotifyExport(id: imported.id, csv: "Track URI,Track Name,Album Image URL\nspotify:track:3OYqNt713cxVT3R0idEfZp,V Limo,https://art/x\nspotify:track:4pfwYNLVhn9NVHQ9yew18M,Chinatown,\n")
        #expect(exp.source == .export && exp.tracks.count == 2 && exp.tracks[1].thumbnail == "https://img/big" && exp.tracks[0].thumbnail == "https://art/x")
        // failed resync keeps the stored list with a note
        h.http.handler = { _ in HTTPResponse(status: 500) }
        let again = try await h.services.playlists.spotifyPlaylist(id: imported.id, refresh: true)
        #expect(again.tracks.count == 2 && again.note?.hasPrefix("Couldn't resync with Spotify") == true)
        // art on play updates track, stored playlist and queue
        h.http.handler = { _ in FakeHTTP.json(#"{"thumbnail_url":"https://art/track"}"#) }
        let vid = "spotify_3OYqNt713cxVT3R0idEfZp"
        try h.services.store.db.execute("DELETE FROM spotify_art")
        _ = await h.services.queue.replace([h.services.store.tracks.track(vid)!], index: 0)
        await h.services.playlists.artOnPlay(videoId: vid)
        #expect(h.services.store.tracks.track(vid)?.thumbnail == "https://art/track")
        #expect(await h.services.queue.current().items[0].track.thumbnail == "https://art/track")
        try await h.services.playlists.removeSpotify(id: imported.id)
        #expect(try await h.services.playlists.spotifyPlaylists().isEmpty)
    }
}

@Suite struct LastFmTests {
    /// The spec's vector prints base string `...artistCheremethod...` (the artist value there is effectively "Chere").
    @Test func signerVectorAndExclusions() {
        let p = ["method": "track.love", "api_key": "abc", "sk": "xyz", "artist": "Chere", "track": "Believe"]
        #expect(LastFmSigner.signature(p, secret: "shh") == "64f04c6aec23b2eea80b7e2ced2aee4c")
        var q = p; q["format"] = "json"; q["callback"] = "x"
        #expect(LastFmSigner.signature(q, secret: "shh") == "64f04c6aec23b2eea80b7e2ced2aee4c")
        #expect(LastFmSigner.signature(["artist": "Björk ♥", "a": "1"], secret: "s") == Digest.md5Hex("a1artistBjörk ♥s"))
    }

    @Test func authSessionAndRequests() async throws {
        let h = try Harness()
        let lf = h.services.lastfm
        await #expect(throws: YTPError.self) { _ = try await lf.authURL(callback: "ytp://lastfm") }
        try await lf.setKeys(apiKey: "key", apiSecret: "secret")
        let url = try await lf.authURL(callback: "ytp://lastfm")
        #expect(url.absoluteString == "https://www.last.fm/api/auth/?api_key=key&cb=ytp%3A%2F%2Flastfm")
        h.http.handler = { _ in FakeHTTP.json(#"{"session":{"name":"me","key":"SK"}}"#) }
        #expect(try await lf.completeAuth(token: "tok") == "me")
        var info = await lf.info()
        #expect(info == LastFmInfo(configured: true, connected: true, username: "me"))
        let body = String(decoding: h.http.requests[0].body ?? Data(), as: UTF8.self)
        #expect(body.contains("method=auth.getSession") && body.contains("api_sig=") && body.contains("format=json"))
        h.http.handler = { _ in FakeHTTP.json("{}") }
        try await lf.updateNowPlaying(Track(videoId: "x", title: "T", artist: "A, B", album: "Al", duration: 100))
        let np = String(decoding: h.http.requests.last?.body ?? Data(), as: UTF8.self)
        #expect(np.contains("artist=A&") && np.contains("album=Al") && np.contains("duration=100") && np.contains("sk=SK"))
        h.http.handler = { _ in FakeHTTP.json(#"{"error":9,"message":"Invalid session key"}"#) }
        await #expect(throws: YTPError.unavailable("last.fm track.love error 9: Invalid session key")) { try await lf.setLoved(T("x"), loved: true) }
        await lf.disconnect()
        info = await lf.info()
        #expect(info.connected == false && info.configured)
    }

    @Test func similarIsCachedAndLovedPaged() async throws {
        let h = try Harness()
        h.connectLastfm()
        h.http.handler = { _ in FakeHTTP.json(#"{"similartracks":{"track":[{"name":"S1","match":0.9,"artist":{"name":"A1"}},{"name":"S2","match":"0.5","artist":{"name":"A2"}}]}}"#) }
        let s = try await h.services.lastfm.similar(to: T("x", "Song (Live)", "Band, Other"), limit: 5)
        #expect(s == [LastFmTrackRef(artist: "A1", title: "S1", match: 0.9), LastFmTrackRef(artist: "A2", title: "S2", match: 0.5)])
        let q = h.http.requests[0].url.absoluteString
        #expect(q.contains("artist=Band") && q.contains("track=song") && q.contains("limit=5") && h.http.requests[0].method == .get)
        _ = try await h.services.lastfm.similar(to: T("x", "Song (Live)", "Band, Other"), limit: 5)
        #expect(h.http.requests.count == 1)
        h.http.handler = { req in
            let page = req.url.absoluteString.contains("page=2") ? 2 : 1
            let track = page == 1 ? #"{"artist":{"name":"A"},"name":"One"}"# : #"{"artist":{"name":"B"},"name":"Two"}"#
            return FakeHTTP.json(#"{"lovedtracks":{"track":[\#(track)],"@attr":{"totalPages":"2"}}}"#)
        }
        #expect(try await h.services.lastfm.lovedTracks().map(\.title) == ["One", "Two"])
    }

    func lib(_ rows: [(Int, String, String, String)]) -> [LastFmSync.LibraryRow] { rows.map { .init(id: $0.0, provider: $0.1, artist: $0.2, title: $0.3) } }

    @Test func twoWayPlan() {
        let library = lib([(1, "file", "Daft Punk", "Around the World"), (2, "spotify", "Beyonce, Jay-Z", "Crazy in Love"),
                           (3, "file", "Old Band", "Unloved Song"), (4, "file", "New Band", "Fresh Song")])
        let loved: [(artist: String, title: String)] = [("Daft Punk", "Around The World"), ("Beyoncé", "Crazy in Love (feat. JAY-Z)"),
                                                        ("Removed Artist", "Removed Song"), ("Lastfm Artist", "New Love")]
        let prev = [LastFmSync.loveKey("Old Band", "Unloved Song"): true, LastFmSync.loveKey("Removed Artist", "Removed Song"): true]
        let p = LastFmSync.plan(library: library, loved: loved, prev: prev)
        #expect(p.love.map(\.title) == ["Fresh Song"] && p.add.map(\.title) == ["New Love"])
        #expect(p.remove.count == 1 && p.remove[0].ids == [3] && p.unlove.count == 1)
        #expect(p.both.contains(LastFmSync.loveKey("Beyonce", "Crazy in Love")) && p.both.contains(LastFmSync.loveKey("Daft Punk", "Around the World")))
        let first = LastFmSync.plan(library: library, loved: loved, prev: [:])
        #expect(first.remove.isEmpty && first.unlove.isEmpty && first.love.count == 2)
        #expect(LastFmSync.safetyMessage(p, prevCount: 2) == nil)
        var big = LastFmSync.Plan()
        big.remove = (0..<30).map { ("k\($0)", [$0]) }
        #expect(LastFmSync.safetyMessage(big, prevCount: 100)?.hasPrefix("stopped: this sync would remove 30 songs") == true)
        #expect(LastFmSync.safetyMessage(big, prevCount: 1000) == nil)
        #expect(LastFmSync.summary(loved: 3, unloved: 1, removed: 2, added: 4, failed: 1) == "♥ 3 on Last.fm · +4 to library · un-loved 1 · removed 2 · 1 failed")
    }

    @Test func twoWaySyncJob() async throws {
        let h = try Harness()
        h.connectLastfm()
        h.youtube.songs["New Artist New Love"] = [T("aaaaaaaaaaa", "New Love", "New Artist")]
        let db = h.services.store.db
        try db.execute("INSERT INTO liked(provider,provider_id,title,artist,video_id,status,added_at) VALUES('file','1','Fresh Song','New Band',NULL,'unmatched',1)")
        h.http.handler = { req in
            let body = String(decoding: req.body ?? Data(), as: UTF8.self)
            if req.method == .get { return FakeHTTP.json(#"{"lovedtracks":{"track":[{"artist":{"name":"New Artist"},"name":"New Love"}],"@attr":{"totalPages":"1"}}}"#) }
            _ = body
            return FakeHTTP.json("{}")
        }
        _ = try await h.services.imports.syncLastfmLoves()
        await h.services.imports.waitForJobs()
        let job = try #require(await h.services.imports.jobs().first)
        #expect(job.status == .done && job.provider == "lastfm-sync" && job.note == "♥ 1 on Last.fm · +1 to library")
        let loves = h.http.requests.filter { $0.method == .post }.map { String(decoding: $0.body ?? Data(), as: UTF8.self) }
        #expect(loves.contains { $0.contains("method=track.love") && $0.contains("track=Fresh%20Song") })
        #expect(try await h.services.library.liked(LikedFilter(provider: "lastfm")).first?.track?.videoId == "aaaaaaaaaaa")
        let saved = try db.query("SELECT key, lf_seen FROM lastfm_sync ORDER BY key")
        #expect(saved.count == 2)
    }

    @Test func pullRemovesUnloved() async throws {
        let h = try Harness()
        h.connectLastfm()
        let db = h.services.store.db
        try db.execute("INSERT INTO liked(provider,provider_id,title,artist,status,added_at) VALUES('lastfm','gone artist|gone','Gone','Gone Artist','unmatched',1),('file','x','Have','Elsewhere','unmatched',1)")
        h.http.handler = { _ in FakeHTTP.json(#"{"lovedtracks":{"track":[{"artist":{"name":"Elsewhere"},"name":"Have"},{"artist":{"name":"New"},"name":"Song"}],"@attr":{"totalPages":"1"}}}"#) }
        h.youtube.songs["New Song"] = [T("aaaaaaaaaaa", "Song", "New")]
        _ = try await h.services.imports.importLastfmLoves()
        await h.services.imports.waitForJobs()
        let rows = try await h.services.library.liked(LikedFilter(provider: "lastfm"))
        #expect(rows.map(\.title) == ["Song"])
    }
}

@Suite struct PlexJellyfinTests {
    @Test func plexParsingAndStreams() throws {
        let m = try JSONValue.parse(Data(#"{"ratingKey":"42","title":"Song","grandparentTitle":"Band","parentTitle":"Album","duration":201500,"thumb":"/library/metadata/40/thumb/1","Media":[{"audioCodec":"flac","Part":[{"key":"/library/parts/9/file.flac"}]}]}"#.utf8))
        let item = try #require(PlexClient.parse(m))
        #expect(item.videoId == "plex_42" && item.artist == "Band" && item.duration == 201 && item.album == "Album" && item.thumbnail == "ytp-plex:///library/metadata/40/thumb/1")
        #expect(PlexClient.parse(try JSONValue.parse(Data(#"{"ratingKey":"1","title":"x"}"#.utf8))) == nil)
        let s = PlexClient.streamURL(base: "http://p:32400", token: "t k", clientId: "cid", item: item, budget: nil)
        #expect(s.url.absoluteString == "http://p:32400/library/parts/9/file.flac?X-Plex-Token=t%20k" && s.kbps == 1000 && !s.isTranscode)
        let low = PlexClient.streamURL(base: "http://p:32400", token: "t", clientId: "cid", item: item, budget: 128)
        #expect(low.isTranscode && low.kbps == 128 && low.url.absoluteString.contains("musicBitrate=128") && low.url.absoluteString.contains("path=%2Flibrary%2Fmetadata%2F42"))
        var opus = item; opus.codec = "opus"
        #expect(PlexClient.streamURL(base: "http://p", token: "t", clientId: "c", item: opus, budget: nil).isTranscode)
        var mp3 = item; mp3.codec = "mp3"
        let d = PlexClient.streamURL(base: "http://p", token: "t", clientId: "c", item: mp3, budget: 320)
        #expect(!d.isTranscode && d.kbps == 320)
        #expect(StreamMath.plexBitrate(nil) == 320 && StreamMath.plexBitrate(200) == 192 && StreamMath.plexBitrate(96) == 96 && StreamMath.plexBitrate(10) == 64)
    }

    /// After a YouTube song the quality budget is YouTube's (one stall caps it near 48 kbps): a LAN Plex server still
    /// plays the original file (byte ranges, a length, a preroll the queue player can hold); a transcode is HLS.
    @Test func plexOnTheLocalNetworkPlaysDirectAndTranscodesAreHLS() throws {
        let flac = LibraryItem(source: .plex, itemId: "42", title: "Song", artist: "Band", codec: "flac", partKey: "/library/parts/9/file.flac")
        let lan = PlexClient.streamURL(base: "http://192.168.0.243:32400", token: "tok", clientId: "cid", item: flac, budget: 48)
        #expect(!lan.isTranscode && lan.url.absoluteString == "http://192.168.0.243:32400/library/parts/9/file.flac?X-Plex-Token=tok")
        #expect(lan.headers["X-Plex-Token"] == "tok")
        for host in ["http://10.0.0.2:32400", "http://172.20.1.1:32400", "https://192-168-1-5.abc123.plex.direct:32400", "http://nas.local:32400"] {
            #expect(PlexClient.isLocalNetwork(host), "\(host)")
            #expect(!PlexClient.streamURL(base: host, token: "t", clientId: "c", item: flac, budget: 96).isTranscode)
        }
        for host in ["https://plex.example.com", "http://8.8.8.8:32400", "https://1-2-3-4.abc.plex.direct:32400", "http://172.32.0.1"] {
            #expect(!PlexClient.isLocalNetwork(host), "\(host)")
        }
        // Remote with a tight budget: an HLS transcode with its own session, the token in the query and the headers.
        let remote = PlexClient.streamURL(base: "https://plex.example.com", token: "tok", clientId: "cid", item: flac, budget: 128, session: "s1")
        let u = remote.url.absoluteString
        #expect(remote.isTranscode && remote.kbps == 128 && remote.headers["X-Plex-Token"] == "tok")
        #expect(u.hasPrefix("https://plex.example.com/music/:/transcode/universal/start.m3u8?") && u.contains("protocol=hls") && u.contains("session=s1"))
        #expect(!u.contains("start.mp3"))
        // A codec AVPlayer can't play is transcoded even on the LAN.
        var opus = flac; opus.codec = "opus"
        #expect(PlexClient.streamURL(base: "http://192.168.0.243:32400", token: "t", clientId: "c", item: opus, budget: nil).isTranscode)
    }

    @Test func jellyfinParsingIdsAndStreams() throws {
        #expect(JellyfinClient.normalizeItemID("ABCDEF01-2345-6789-abcd-ef0123456789") == "abcdef0123456789abcdef0123456789")
        #expect(JellyfinClient.normalizeItemID("short") == nil)
        let m = try JSONValue.parse(Data(#"{"Id":"0123456789abcdef0123456789abcdef","Name":"Song","AlbumArtist":"Band","Artists":["A","B"],"Album":"Al","RunTimeTicks":2015000000,"ImageTags":{"Primary":"x"},"MediaSources":[{"Container":"flac","MediaStreams":[{"Type":"Audio","Codec":"flac"}]}]}"#.utf8))
        let item = try #require(JellyfinClient.parse(m))
        #expect(item.videoId == "jf_0123456789abcdef0123456789abcdef" && item.artist == "A, B" && item.duration == 201 && item.codec == "flac" && item.thumbnail != nil)
        #expect(JellyfinClient.pickCodec(container: "mkv", streamCodec: "opus") == "mkv")
        #expect(JellyfinClient.pickCodec(container: "mov,mp4,m4a,3gp", streamCodec: "aac") == "aac")
        #expect(JellyfinClient.pickCodec(container: nil, streamCodec: nil) == nil)
        let direct = JellyfinClient.buildStreamURL(base: "http://j", token: "tok", deviceId: "dev", itemId: "id", codec: "flac", budget: nil)
        #expect(direct.url.absoluteString == "http://j/Audio/id/stream?static=true&api_key=tok" && direct.kbps == 1000)
        let tc = JellyfinClient.buildStreamURL(base: "http://j", token: "tok", deviceId: "dev", itemId: "id", codec: "flac", budget: 192)
        #expect(tc.isTranscode && tc.url.absoluteString == "http://j/Audio/id/stream.mp3?audioCodec=mp3&audioBitRate=192000&deviceId=dev&api_key=tok")
        #expect(JellyfinClient.buildStreamURL(base: "http://j", token: "t", deviceId: "d", itemId: "i", codec: "vorbis", budget: nil).isTranscode)
        #expect(try JellyfinClient.normalizeURL("jf.local:8096/") == "http://jf.local:8096")
        #expect(throws: YTPError.badRequest("Enter the Jellyfin server address")) { _ = try JellyfinClient.normalizeURL(" ") }
    }

    func plexHit(_ id: String, _ title: String, _ artist: String, album: String? = nil, dur: Int = 200) -> String {
        #"{"ratingKey":"\#(id)","title":"\#(title)","grandparentTitle":"\#(artist)","parentTitle":"\#(album ?? "")","duration":\#(dur * 1000),"Media":[{"audioCodec":"mp3","Part":[{"key":"/library/parts/\#(id)/f.mp3"}]}]}"#
    }

    @Test func plexMatchingCachesAndManualPicks() async throws {
        let h = try Harness()
        h.kv.set(SettingsKey.plexURL, "http://plex:32400"); h.secrets.setSecret(SecretKey.plexToken, "tok")
        let hits = "[\(plexHit("1", "Get Lucky (Live)", "Daft Punk", album: "Live 2013")),\(plexHit("2", "Get Lucky", "Daft Punk", album: "RAM")),\(plexHit("3", "Other", "Someone"))]"
        h.http.handler = { req in
            if req.url.path == "/hubs/search" { return FakeHTTP.json(#"{"MediaContainer":{"Hub":[{"type":"track","Metadata":\#(hits)},{"type":"artist","Metadata":[]}]}}"#) }
            if req.url.path.hasPrefix("/library/metadata/") {
                let id = req.url.lastPathComponent
                if id == "gone" { return HTTPResponse(status: 404) }
                return FakeHTTP.json(#"{"MediaContainer":{"Metadata":[\#(self.plexHit(id, "Picked", "P"))]}}"#)
            }
            return HTTPResponse(status: 404)
        }
        let want = Track(videoId: "dQw4w9WgXcQ", title: "Get Lucky", artist: "Daft Punk", duration: 200)
        let item = try #require(try await h.services.plex.findItem(for: want))
        #expect(item.itemId == "2")      // live copy ranks below the studio one
        let n = h.http.requests.count
        #expect(try await h.services.plex.findItem(for: want)?.itemId == "2")
        #expect(h.http.requests.count == n)    // cached
        let choice = try await h.services.plex.choice(for: want)
        #expect(choice.mode == .auto && choice.current == "2" && choice.candidates.first?.track.videoId == "plex_2")
        #expect(choice.candidates.contains { $0.live && $0.track.videoId == "plex_1" } && !choice.candidates.contains { $0.track.videoId == "plex_3" })
        // manual pick wins; off blocks; auto forgets
        _ = try await h.services.plex.setMatch(videoId: want.videoId, itemId: "9")
        #expect(try await h.services.plex.findItem(for: want)?.itemId == "9")
        #expect(try await h.services.plex.choice(for: want).mode == .picked)
        try await h.services.plex.clearMatch(videoId: want.videoId, mode: .off)
        #expect(try await h.services.plex.findItem(for: want) == nil)
        let off = try await h.services.plex.choice(for: want)
        #expect(off.mode == .off && off.current == nil)
        try await h.services.plex.clearMatch(videoId: want.videoId, mode: .auto)
        #expect(try await h.services.plex.findItem(for: want)?.itemId == "2")
        await #expect(throws: YTPError.badRequest("that track is no longer on the Plex server")) { _ = try await h.services.plex.setMatch(videoId: want.videoId, itemId: "gone") }
        // a Plex-only id resolves through the server and is stored
        #expect(try await h.services.plex.findItem(for: T("plex_55"))?.itemId == "55")
        // negative matches are remembered for 3 days
        h.http.handler = { _ in FakeHTTP.json(#"{"MediaContainer":{"Hub":[]}}"#) }
        let unknown = Track(videoId: "zzzzzzzzzzz", title: "Nothing", artist: "Nobody")
        #expect(try await h.services.plex.findItem(for: unknown) == nil)
        let count = h.http.requests.count
        #expect(try await h.services.plex.findItem(for: unknown) == nil && h.http.requests.count == count)
        h.clock.advance(4 * 86400)
        _ = try await h.services.plex.findItem(for: unknown)
        #expect(h.http.requests.count > count)
    }

    @Test func plexSignInFlow() async throws {
        let h = try Harness()
        h.http.handler = { req in
            if req.method == .post && req.url.path == "/api/v2/pins" { return FakeHTTP.json(#"{"id":77,"code":"ABCD"}"#) }
            if req.url.path == "/api/v2/pins/77" { return FakeHTTP.json(h.secrets.secret(SecretKey.plexAccountToken) == nil && h.http.requests.filter({ $0.url.path == "/api/v2/pins/77" }).count < 2 ? #"{"authToken":null}"# : #"{"authToken":"acct"}"#) }
            if req.url.path == "/api/v2/resources" { return FakeHTTP.json(#"[{"name":"Home","provides":"server","clientIdentifier":"c1","owned":true,"accessToken":"srv","connections":[{"uri":"https://x.plex.direct","local":false,"relay":false}]},{"name":"Player","provides":"player","clientIdentifier":"c2"}]"#) }
            if req.url.path == "/identity" { return FakeHTTP.json(#"{"MediaContainer":{"machineIdentifier":"m"}}"#) }
            return HTTPResponse(status: 404)
        }
        let pin = try await h.services.plex.startPin()
        #expect(pin.id == 77 && pin.authUrl.hasPrefix("https://app.plex.tv/auth#?clientID=") && pin.authUrl.hasSuffix("context%5Bdevice%5D%5Bproduct%5D=ytp"))
        #expect(h.http.requests[0].headers["X-Plex-Product"] == "ytp")
        #expect(try await h.services.plex.checkPin(id: 77) == false)
        #expect(try await h.services.plex.checkPin(id: 77) == true)
        let servers = try await h.services.plex.servers()
        #expect(servers.count == 1 && servers[0].accessToken == "srv" && servers[0].connections[0].uri == "https://x.plex.direct")
        try await h.services.plex.setServer(url: "http://192.168.1.2:32400/", token: "srv")
        let info = await h.services.plex.info()
        #expect(info == PlexInfo(connected: true, url: "http://192.168.1.2:32400", loggedIn: true))
        await h.services.plex.disconnect()
        #expect(await h.services.plex.info() == PlexInfo())
        await #expect(throws: YTPError.notConfigured("not logged in to plex.tv")) { _ = try await h.services.plex.servers() }
    }

    @Test func jellyfinConnectErrors() async throws {
        let h = try Harness()
        h.http.handler = { req in
            switch req.url.path {
            case "/System/Info/Public": return FakeHTTP.json(#"{"Id":"srv","ServerName":"My JF"}"#)
            case "/Users/AuthenticateByName":
                let body = String(decoding: req.body ?? Data(), as: UTF8.self)
                if body.contains("bad") { return HTTPResponse(status: 401) }
                return FakeHTTP.json(#"{"AccessToken":"AT","User":{"Id":"0123456789ABCDEF0123456789ABCDEF","Name":"bob"}}"#)
            default: return HTTPResponse(status: 404)
            }
        }
        await #expect(throws: YTPError.badRequest("Wrong user name or password")) { _ = try await h.services.jellyfin.connect(url: "jf:8096", username: "bob", password: "bad") }
        let info = try await h.services.jellyfin.connect(url: "jf:8096", username: "bob", password: "pw")
        #expect(info == JellyfinInfo(connected: true, url: "http://jf:8096", serverName: "My JF", user: "bob"))
        #expect(h.kv.string(SettingsKey.jellyfinUserId) == "0123456789abcdef0123456789abcdef")
        let authHeader = try #require(h.http.requests.last?.headers["Authorization"])
        #expect(authHeader.hasPrefix("MediaBrowser Client=\"ytp\", Device=\"ytp ios\", DeviceId=\""))
        await h.services.jellyfin.disconnect()
        #expect(await h.services.jellyfin.info().connected == false)
        h.http.handler = { _ in HTTPResponse(status: 200, body: Data("<html>".utf8)) }
        await #expect(throws: YTPError.badRequest("That address doesn't look like a Jellyfin server")) { _ = try await h.services.jellyfin.connect(url: "x", username: "u", password: "p") }
    }
}

@Suite struct FolderTests {
    func row(_ title: String, _ artist: String, path: String? = nil, playable: Bool = true) -> FolderFileRow {
        FolderFileRow(path: path ?? "\(artist)/\(title).mp3", id: Matching.localId(artist: artist, title: title), title: title, artist: artist, duration: 200,
                      normTitle: Matching.normalize(title), normArtist: Matching.primaryArtist(artist), cover: "embedded", playable: playable)
    }

    @Test func indexSearchMatchAndPicks() async throws {
        let h = try Harness()
        let f = h.services.folder
        f.upsert([row("Get Lucky", "Daft Punk"), row("Get Lucky (Live)", "Daft Punk"), row("Opus Song", "X", playable: false), row("Other", "Y")])
        f.upsert([row("Get Lucky", "Daft Punk")])           // upsert by path
        let notReady = await f.isReady()
        #expect(f.rows().count == 4 && !notReady)
        h.kv.set(SettingsKey.folderBookmark, "abc")
        let ready = await f.isReady()
        #expect(ready)
        let hits = try await f.search("daft lucky", limit: 30)
        #expect(hits.map(\.title) == ["Get Lucky", "Get Lucky (Live)"] && hits[0].thumbnail?.hasPrefix("ytp-folder://local_") == true)
        #expect(try await f.search("opus", limit: 30).isEmpty)       // unplayable files are not offered
        let want = Track(videoId: "dQw4w9WgXcQ", title: "Get Lucky", artist: "Daft Punk", duration: 200)
        #expect(try await f.findItem(for: want)?.title == "Get Lucky")
        let c = try await f.choice(for: want)
        #expect(c.mode == .auto && c.current == String(Matching.localId(artist: "Daft Punk", title: "Get Lucky").dropFirst(6)) && c.candidates.count >= 2)
        let live = Matching.localId(artist: "Daft Punk", title: "Get Lucky (Live)")
        _ = try await f.setMatch(videoId: want.videoId, itemId: live)
        #expect(try await f.findItem(for: want)?.title == "Get Lucky (Live)")
        try await f.clearMatch(videoId: want.videoId, mode: .off)
        #expect(try await f.findItem(for: want) == nil)
        await #expect(throws: YTPError.badRequest("That file isn't in the music folder any more")) { _ = try await f.setMatch(videoId: "x", itemId: "local_0000000000000000") }
        // local ids resolve by id
        let own = try await f.findItem(for: T(Matching.localId(artist: "Other", title: "Y"), "x"))
        #expect(own == nil)
        #expect(f.randomRows(10).allSatisfy { $0.playable })
        f.remove(paths: ["Y/Other.mp3"])
        #expect(f.rows().count == 3)
        f.removeAll()
        #expect(f.rows().isEmpty)
    }

    @Test func librarySearchMergesDedupesAndHomeShelves() async throws {
        let h = try Harness()
        h.kv.set(SettingsKey.folderBookmark, "abc")
        h.services.folder.upsert([row("Get Lucky", "Daft Punk")])
        h.kv.set(SettingsKey.plexURL, "http://plex:32400"); h.secrets.setSecret(SecretKey.plexToken, "tok")
        h.http.handler = { _ in FakeHTTP.json(#"{"MediaContainer":{"Hub":[{"type":"track","Metadata":[{"ratingKey":"2","title":"Get Lucky","grandparentTitle":"Daft Punk","duration":248000,"Media":[{"audioCodec":"mp3","Part":[{"key":"/p"}]}]},{"ratingKey":"3","title":"Lucky Man","grandparentTitle":"Verve","duration":200000,"Media":[{"audioCodec":"mp3","Part":[{"key":"/p"}]}]}]}]}}"#) }
        // YouTube off: libraries only, priority order (plex first), deduped by name key, every word must match
        try h.setSources([(.plex, true), (.jellyfin, true), (.local, true), (.youtube, false)])
        let r = try await h.services.music.searchAll("get lucky", filter: nil)
        #expect(r.songs.map(\.videoId) == ["plex_2"] && r.fallback == nil)
        #expect(try await h.services.music.searchSongs("lucky", limit: 10).map(\.videoId) == ["plex_2", "plex_3"])
        // library home
        let home = try await h.services.music.home(refresh: false)
        #expect(home.continuation == nil && home.shelves.map(\.title).contains("From your music folder"))
        #expect(try await h.services.music.homeMore(token: "a|b").shelves.isEmpty)
        await #expect(throws: YTPError.badRequest("invalid token")) { _ = try await h.services.music.homeMore(token: "nobar") }
        await #expect(throws: YTPError.notConfigured("YouTube is turned off in Settings → Audio sources")) { _ = try await h.services.music.artist(id: "UC1") }
        await #expect(throws: YTPError.notConfigured("YouTube is turned off in Settings → Audio sources")) { _ = try await h.services.music.discover() }
    }
}

@Suite struct CatalogTests {
    @Test func youtubeOnMergesFolderFirstAndFallsBack() async throws {
        let h = try Harness(cached: ["cachedcache"])
        h.kv.set(SettingsKey.folderBookmark, "abc")
        let row = FolderFileRow(path: "a.mp3", id: Matching.localId(artist: "Daft Punk", title: "Get Lucky"), title: "Get Lucky", artist: "Daft Punk",
                                normTitle: "get lucky", normArtist: "daft punk", cover: nil)
        h.services.folder.upsert([row])
        h.youtube.songs["get lucky"] = [T("aaaaaaaaaaa", "Get Lucky", "Daft Punk"), T("bbbbbbbbbbb", "Get Lucky Too", "Other")]
        h.services.store.tracks.upsert([T("cachedcache", "Get Lucky Cached", "Someone")])
        let ok = try await h.services.music.searchAll("get lucky", filter: nil)
        #expect(ok.songs.map(\.videoId) == [row.id, "bbbbbbbbbbb"])         // folder first, YouTube duplicate dropped
        h.youtube.failSearch = true
        let fb = try await h.services.music.searchAll("get lucky", filter: nil)
        #expect(fb.fallback == "offline" && fb.songs.map(\.videoId) == [row.id, "cachedcache"])
        #expect(try await h.services.music.searchAll("  ", filter: nil) == .empty)
    }

    @Test func shortQueryRequiresExplicitSubmitForYouTube() async throws {
        let h = try Harness()
        h.youtube.songs["x"] = [T("xxxxxxxxxxx", "X Song", "Artist")]
        // Default (debounced typing): 1-char query stays local and never hits YouTube.
        let debounced = try await h.services.music.searchAll("x", filter: .songs)
        #expect(debounced.songs.isEmpty)
        // Explicit submit (`allowShortQuery: true`): 1-char query reaches YouTube.
        let submitted = try await h.services.music.searchAll("x", filter: .songs, allowShortQuery: true)
        #expect(submitted.songs.map(\.videoId) == ["xxxxxxxxxxx"])
    }

    @Test func trackOrFetchAndRadioForLibraryIds() async throws {
        let h = try Harness()
        h.youtube.info["dQw4w9WgXcQ"] = T("dQw4w9WgXcQ", "Never", "Rick")
        #expect(try await h.services.music.track(videoId: "dQw4w9WgXcQ").title == "Never")
        #expect(h.services.store.tracks.track("dQw4w9WgXcQ") != nil)
        await #expect(throws: YTPError.notFound("not found")) { _ = try await h.services.music.track(videoId: Matching.songId(artist: "a", title: "b")) }
        // radio from a YouTube id passes straight to the YouTube radio
        h.youtube.radio["dQw4w9WgXcQ"] = [T("dQw4w9WgXcQ"), T("aaaaaaaaaaa")]
        #expect(try await h.services.music.radio(videoId: "dQw4w9WgXcQ").count == 2)
    }

    @Test func recommenderInterleavesTwoToOne() async throws {
        let h = try Harness()
        h.connectLastfm()
        let seed = T("seedseedsee", "Seed", "Band")
        h.youtube.radio["seedseedsee"] = [seed] + (1...6).map { T("radio\(String(format: "%06d", $0))", "R\($0)", "Radio Artist \($0)") }
        h.youtube.songs["L1 L1"] = []
        h.http.handler = { _ in FakeHTTP.json(#"{"similartracks":{"track":[{"name":"LF1","match":1,"artist":{"name":"LA1"}},{"name":"LF2","match":1,"artist":{"name":"LA2"}}]}}"#) }
        h.youtube.songs["LA1 LF1"] = [T("lflflflflf1", "LF1", "LA1")]
        h.youtube.songs["LA2 LF2"] = [T("lflflflflf2", "LF2", "LA2")]
        let out = try await h.services.recommender.forTrack(seed, limit: 6, exclude: ["radio000002"])
        #expect(out.map(\.title) == ["R1", "LF1", "R3", "LF2", "R4", "R5"])   // excluded/seed picks still consume a turn
        // dedupe by name key even with different ids
        h.youtube.radio["seedseedsee"] = [T("aaaaaaaaaaa", "Same Song", "Art"), T("bbbbbbbbbbb", "Same Song (Official Video)", "Art"), T("seedseedsee", "Seed", "Band")]
        h.http.handler = { _ in FakeHTTP.json(#"{"similartracks":{"track":[]}}"#) }
        let d = try await h.services.recommender.forTrack(seed, limit: 5, exclude: [])
        #expect(d.map(\.videoId) == ["aaaaaaaaaaa"])
    }

    @Test func recommenderLibraryFallbackWithYouTubeOff() async throws {
        let h = try Harness()
        h.kv.set(SettingsKey.folderBookmark, "abc")
        func r(_ t: String, _ a: String) -> FolderFileRow { FolderFileRow(path: "\(a)/\(t).mp3", id: Matching.localId(artist: a, title: t), title: t, artist: a, normTitle: Matching.normalize(t), normArtist: Matching.primaryArtist(a)) }
        h.services.folder.upsert([r("One", "Band"), r("Two", "Band"), r("Three", "Band"), r("Four", "Other"), r("Five", "Third")])
        try h.setSources([(.plex, true), (.jellyfin, true), (.local, true), (.youtube, false)])
        let seed = Track(videoId: Matching.localId(artist: "Band", title: "One"), title: "One", artist: "Band")
        let out = try await h.services.recommender.forTrack(seed, limit: 4, exclude: [])
        #expect(out.count >= 2 && out.count <= 4 && !out.contains { $0.videoId == seed.videoId })   // random fill is SQL RANDOM(), so only bounds are exact
        #expect(Set(out.map(\.videoId)).count == out.count)
    }

    @Test func deferredResolverThresholdsAndNegativeCache() async throws {
        let h = try Harness()
        let d = h.services.deferred
        h.youtube.songs["Daft Punk Get Lucky"] = [T("aaaaaaaaaaa", "Totally Different", "Nobody", duration: 10)]
        h.youtube.videos["Daft Punk Get Lucky"] = [T("vvvvvvvvvvv", "Get Lucky", "Daft Punk", duration: 248)]
        // song search below 0.62 -> video search at 0.8
        #expect(try await d.resolve(artist: "Daft Punk", title: "Get Lucky", duration: 248, force: false)?.videoId == "vvvvvvvvvvv")
        // nothing found: negative cached 7 days, force ignores it
        #expect(try await d.resolve(artist: "No", title: "Match", duration: nil, force: false) == nil)
        let q = h.youtube.songQueries.count
        #expect(try await d.resolve(artist: "No", title: "Match", duration: nil, force: false) == nil && h.youtube.songQueries.count == q)
        _ = try await d.resolve(artist: "No", title: "Match", duration: nil, force: true)
        #expect(h.youtube.songQueries.count > q)
        h.clock.advance(8 * 86400)
        let q2 = h.youtube.songQueries.count
        _ = try await d.resolve(artist: "No", title: "Match", duration: nil, force: false)
        #expect(h.youtube.songQueries.count > q2)
        // remembered picks
        d.remember(artist: "A", title: "B", videoId: "ppppppppppp")
        #expect(d.remembered(artist: "A", title: "B") == .some("ppppppppppp"))
        // YouTube off: error
        try h.setSources([(.plex, true), (.jellyfin, true), (.local, true), (.youtube, false)])
        await #expect(throws: YTPError.notConfigured("YouTube is turned off in Settings → Audio sources")) { _ = try await d.resolve(artist: "Zed", title: "Zed", duration: nil, force: false) }
    }

    @Test func youtubeVideoIdAndOverrides() async throws {
        let h = try Harness()
        let d = h.services.deferred
        #expect(try await d.youtubeVideoID(for: "dQw4w9WgXcQ") == "dQw4w9WgXcQ")
        #expect(try await d.youtubeVideoID(for: "plex_5") == nil)
        let m = h.services.youtubeMatches
        let selfKind = await m.youtubeMatch(videoId: "dQw4w9WgXcQ").kind, plexKind = await m.youtubeMatch(videoId: "plex_5").kind
        #expect(selfKind == .selfVideo && plexKind == .plex)
        let picked = T("ppppppppppp", "Other upload", "A")
        let r = try await m.setYouTubeMatch(videoId: "dQw4w9WgXcQ", track: picked)
        #expect(r.kind == .picked && r.track?.videoId == "ppppppppppp")
        #expect(try await d.youtubeVideoID(for: "dQw4w9WgXcQ") == "ppppppppppp")
        let retried = try await m.retryYouTubeMatch(videoId: "dQw4w9WgXcQ")
        #expect(retried.kind == .selfVideo)
        await #expect(throws: YTPError.badRequest("This song is only in Plex")) { _ = try await m.setYouTubeMatch(videoId: "plex_5", track: picked) }
        await #expect(throws: YTPError.badRequest("Pick a YouTube video")) { _ = try await m.setYouTubeMatch(videoId: "dQw4w9WgXcQ", track: T("plex_9")) }
        // deferred song: matched on first need, thumbnail copied, library entry matched
        let song = Matching.songId(artist: "Daft Punk", title: "Get Lucky")
        h.services.store.tracks.upsert([Track(videoId: song, title: "Get Lucky", artist: "Daft Punk", duration: 248)])
        try h.services.store.db.execute("INSERT INTO liked(provider,provider_id,title,artist,video_id,status,added_at) VALUES('file','k','Get Lucky','Daft Punk',?1,'deferred',1)", [song])
        #expect(await m.youtubeMatch(videoId: song).kind == .unknown)
        h.youtube.songs["Daft Punk Get Lucky"] = [Track(videoId: "aaaaaaaaaaa", title: "Get Lucky", artist: "Daft Punk", duration: 248, thumbnail: "https://t")]
        #expect(try await d.youtubeVideoID(for: song) == "aaaaaaaaaaa")
        #expect(h.services.store.tracks.track(song)?.thumbnail == "https://t")
        #expect(try await h.services.library.liked(LikedFilter()).first?.status == .matched)
        #expect(await m.youtubeMatch(videoId: song).kind == .matched)
    }

    @Test func artworkResolver() async throws {
        let h = try Harness()
        h.kv.set(SettingsKey.plexURL, "http://plex:32400"); h.secrets.setSecret(SecretKey.plexToken, "tok")
        h.kv.set(SettingsKey.jellyfinURL, "http://jf"); h.secrets.setSecret(SecretKey.jellyfinToken, "jt")
        let a = h.services.artwork
        #expect(await a.url(for: "https://x/y.jpg")?.absoluteString == "https://x/y.jpg")
        let plex = try #require(await a.url(for: "ytp-plex:///library/metadata/40/thumb/1")?.absoluteString)
        #expect(plex.hasPrefix("http://plex:32400/photo/:/transcode?width=400&height=400&minSize=1&upscale=1&url=%2Flibrary%2Fmetadata%2F40%2Fthumb%2F1") && plex.hasSuffix("X-Plex-Token=tok"))
        #expect(await a.url(for: "ytp-plex:///library/metadata/../x") == nil)
        #expect(await a.url(for: "ytp-jf://abc")?.absoluteString == "http://jf/Items/abc/Images/Primary?maxWidth=400&maxHeight=400&quality=90&api_key=jt")
        let noFolder = await a.url(for: "ytp-folder://local_0123456789abcdef"), noneURL = await a.url(for: nil)
        #expect(noFolder == nil && noneURL == nil)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("art-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data([1]).write(to: dir.appendingPathComponent("local_0123456789abcdef.jpg"))
        a.setFolderArtDirectory(dir)
        #expect(await a.url(for: "ytp-folder://local_0123456789abcdef")?.lastPathComponent == "local_0123456789abcdef.jpg")
    }

    @Test func discoverShelvesAndCache() async throws {
        let h = try Harness()
        h.services.store.tracks.upsert([T("seedseedsee", "Seed Song", "Band")])
        try h.services.store.db.execute("INSERT INTO history(video_id,played_at,source,profile) VALUES('seedseedsee',5,'youtube','main')")
        h.youtube.radio["seedseedsee"] = [T("aaaaaaaaaaa", "Rec", "Someone")]
        let shelves = try await h.services.music.discover()
        #expect(shelves.map(\.title) == ["Because you played Seed Song"] && shelves[0].items.count == 1)
        h.youtube.radio["seedseedsee"] = []
        #expect(try await h.services.music.discover() == shelves)   // cached for an hour
    }

    @Test func discoverWithoutLastFmOrHistoryEmitsNoEmptyShelf() async throws {
        let h = try Harness()
        let shelves = try await h.services.music.discover()
        #expect(shelves.isEmpty)
        #expect([Shelf(title: "Empty", items: []), Shelf(title: "Blank", items: [HomeItem(kind: .song, title: " ")]),
                 Shelf(title: "Ok", items: [HomeItem(kind: .song, title: "x"), HomeItem(kind: .song, title: "")])].nonEmptyShelves
                == [Shelf(title: "Ok", items: [HomeItem(kind: .song, title: "x")])])
    }
}
