import Foundation
import Testing
import YTPCore
@testable import YTPYouTube

/// Real YouTube, anonymous (spec-server 11.2, spec-playback 8.3.1-8.3.3). Opt-in: `YTP_LIVE=1 swift test --filter LiveTests`.
/// Asserts shapes and counts, never exact titles. Results are printed (`[live] …`).
private let live = ProcessInfo.processInfo.environment["YTP_LIVE"] == "1"
/// One process-wide session: on Linux, FoundationNetworking crashes when a URLSession is deallocated
/// (`_MultiHandle deallocated with non-zero retain count`). The app keeps a single transport for its lifetime too.
private let sharedHTTP = URLSessionTransport()

/// One governor for the whole run, as in the app: the live suite is paced like real use.
private let liveGovernor = YouTubeGovernor(clock: SystemClock())

private func liveStack() -> (YouTubeMusicClient, InnerTubeClient) {
    let settings = MemoryKV()
    let client = InnerTubeClient(http: sharedHTTP, settings: settings, secrets: InMemorySecretStore(), clock: SystemClock(),
                                 random: SystemRandom(), changes: ChangeBroadcaster(), governor: liveGovernor)
    return (YouTubeMusicClient(client: client, cache: MemoryCache(), settings: settings, clock: SystemClock()), client)
}

private func say(_ s: String) { print("[live] \(s)") }

@Suite(.serialized, .enabled(if: live)) struct LiveTests {
    @Test func searchAndSearchAll() async throws {
        let (api, _) = liveStack()
        let songs = try await api.searchSongs("Daft Punk One More Time", limit: 10)
        say("search songs: \(songs.count), first \(songs.first.map { "\($0.videoId) \($0.title) / \($0.artist) \($0.duration ?? -1)s" } ?? "-")")
        #expect(!songs.isEmpty)
        let first = try #require(songs.first)
        #expect(MediaID.isYouTubeId(first.videoId) && !first.title.isEmpty && !first.artist.isEmpty)
        #expect((60...900).contains(first.duration ?? 0))

        let all = try await api.searchAll("Daft Punk", filter: nil)
        say("search all: top \(all.top?.kind.rawValue ?? "-") \(all.top?.title ?? ""), songs \(all.songs.count), albums \(all.albums.count), videos \(all.videos.count), playlists \(all.playlists.count)")
        #expect(all.top != nil)
        let artists = try await api.searchAll("Daft Punk", filter: .artists)
        let albums = try await api.searchAll("Daft Punk", filter: .albums)
        say("search artists \(artists.artists.count) (+top \(artists.top?.kind.rawValue ?? "-")), albums \(albums.albums.count)")
        #expect(!(artists.artists.isEmpty && artists.top == nil))
        #expect(!albums.albums.isEmpty || albums.top?.kind == .album)
        let videos = try await api.searchVideos("Daft Punk live", limit: 5)
        #expect(!videos.isEmpty)
    }

    @Test func artistGridAlbum() async throws {
        let (api, _) = liveStack()
        let id = try #require(try await api.artistID(forName: "Daft Punk"))
        let a = try await api.artist(id: id)
        say("artist \(id): \(a.name), top songs \(a.topSongs.count), shelves \(a.shelves.map(\.title)), radio \(a.radioPlaylistId ?? "-")")
        #expect(!a.name.isEmpty && !a.topSongs.isEmpty && !a.shelves.isEmpty)
        if let more = a.shelves.compactMap(\.more).first(where: { $0.browseId.hasPrefix("MPAD") }) {
            let grid = try await api.browseGrid(id: more.browseId, params: more.params)
            say("grid \(more.browseId): \(grid.title) \(grid.items.count) items")
            #expect(!grid.items.isEmpty)
        }
        let albumHit = try await api.searchAll("Daft Punk Discovery", filter: .albums)
        let albumId = try #require((albumHit.albums + [albumHit.top].compactMap { $0 }).compactMap(\.browseId).first { $0.hasPrefix("MPRE") })
        let tracks = try await api.playlistTracks(id: albumId, limit: 500)
        let info = try await api.playlistInfo(id: albumId)
        say("album \(albumId): \(info.title ?? "-") by \(info.artist ?? "-"), \(tracks.count) tracks")
        #expect(tracks.count > 5)
        #expect(tracks.allSatisfy { !$0.artist.isEmpty })
    }

    @Test func largePlaylistPaging() async throws {
        let (api, _) = liveStack()
        let tracks = try await api.playlistTracks(id: "PLQCXKl33aBijHlP4kjmQNP1TTeBlnKPoc", limit: 250)
        say("large playlist: \(tracks.count) tracks (page size 100)")
        #expect(tracks.count > 100)
        #expect(Set(tracks.map(\.videoId)).count == tracks.count)
    }

    @Test func radio() async throws {
        let (api, _) = liveStack()
        let r = try await api.watchPlaylist(videoId: "FGBhQbmPwH8", playlistId: nil, limit: 50)
        say("radio: \(r.count) tracks, seed first \(r.first?.videoId == "FGBhQbmPwH8")")
        #expect(r.count >= 20)
        #expect(r.first?.videoId == "FGBhQbmPwH8")
        #expect(Set(r.map(\.videoId)).count == r.count)
    }

    @Test func homeAndMore() async throws {
        let (api, _) = liveStack()
        let feed = try await api.home(refresh: true)
        say("home: \(feed.shelves.count) shelves \(feed.shelves.prefix(4).map(\.title)), continuation \(feed.continuation != nil)")
        #expect(!feed.shelves.isEmpty)
        if let c = feed.continuation {
            let more = try await api.homeMore(token: c)
            say("home more: \(more.shelves.count) shelves")
            #expect(!more.shelves.isEmpty)
        }
    }

    @Test func signatureTimestampAndSongInfo() async throws {
        let (api, client) = liveStack()
        let sts = await client.signatureTimestamp()
        say("sts: \(sts)")
        #expect((10000...99999).contains(sts))
        let t = try await api.songInfo(videoId: "FGBhQbmPwH8")
        say("song info: \(t.title) / \(t.artist) \(t.duration ?? -1)s")
        #expect(!t.title.isEmpty)
        // The `next` fallback gives the same title.
        let n = try await client.post("next", body: ["videoId": "FGBhQbmPwH8", "isAudioOnly": true, "enablePersistentPlaylistPanel": true])
        #expect(PageParsers.parsePanelItems(n).first?.title == t.title)
    }

    // MARK: Stream resolution

    /// Range checks against googlevideo with the resolver's headers.
    static func rangeCheck(_ r: ResolvedAudio, http: URLSessionTransport) async throws -> (first: Int, mid: Int?, kbps: Int) {
        var headers = r.headers
        headers["Accept-Encoding"] = "identity"
        headers["Range"] = "bytes=0-1023"
        let head = try await http.send(HTTPRequest(url: r.url, headers: headers, timeout: 30))
        #expect(head.status == 206)
        #expect(head.header("content-type")?.hasPrefix("audio/mp4") == true)
        if let total = r.contentLength { #expect(head.header("content-range") == "bytes 0-1023/\(total)") }
        #expect(head.body.count >= 8 && String(decoding: head.body[4..<8], as: UTF8.self) == "ftyp")
        // Past the first MiB (ANDROID_VR's PO-token wall), two 4 MiB-ish chunks for throughput.
        guard let total = r.contentLength, total > 2_200_000 else { return (head.status, nil, 0) }
        let started = Date()
        var got = 0
        var midStatus = 0
        var start: Int64 = 1_048_576
        while start < total && got < 8_388_608 {
            let end = min(total - 1, start + 4_194_303)
            headers["Range"] = "bytes=\(start)-\(end)"
            let resp = try await http.send(HTTPRequest(url: r.url, headers: headers, timeout: 60))
            midStatus = resp.status
            guard resp.status == 206 else { break }
            got += resp.body.count
            start = end + 1
        }
        let kbps = Int(Double(got) * 8 / 1000 / max(Date().timeIntervalSince(started), 0.001))
        return (head.status, midStatus, kbps)
    }

    @Test func resolveKnownIds() async throws {
        let http = sharedHTTP
        let (api, _) = liveStack()
        let topic = try await api.searchSongs("Daft Punk Get Lucky", limit: 3).first?.videoId ?? "5NV6Rdv1a3I"
        let mix = try await api.searchVideos("lofi hip hop 1 hour mix", limit: 5).first { ($0.duration ?? 0) > 2400 }?.videoId
        let ids = ["dQw4w9WgXcQ", topic] + [mix].compactMap { $0 }
        let resolver = InnerTubeStreamResolver(http: http, settings: MemoryKV(), clock: SystemClock(), random: SystemRandom())
        var ok = 0
        for id in ids {
            do {
                let r = try await resolver.resolve(videoId: id, level: .high, options: .default)
                let check = try await Self.rangeCheck(r, http: http)
                say("resolve \(id): client \(r.client.rawValue) itag \(r.itag) \(r.kbps ?? 0) kbps, \(r.contentLength ?? 0) B, \(Int(r.durationSeconds ?? 0)) s, expires in \(Int(r.expiresAt.timeIntervalSinceNow / 60)) min; range 0-1023 → \(check.first), past 1 MiB → \(check.mid.map(String.init) ?? "n/a"), \(check.kbps) kbps")
                #expect([140, 141, 139].contains(r.itag))
                #expect(r.mime.hasPrefix("audio/mp4"))
                #expect((r.kbps ?? 0) >= 40)
                #expect(r.expiresAt > Date())
                #expect((r.contentLength ?? 0) > 100_000)
                if let mid = check.mid { #expect(mid == 206) }
                if check.kbps > 0 { #expect(check.kbps > 3 * (r.kbps ?? 130)) } // not throttled
                ok += 1
            } catch {
                say("resolve \(id): FAILED \(error)")
                Issue.record("resolve \(id): \(error)")
            }
        }
        #expect(ok == ids.count)
    }

    @Test func clientMatrix() async throws {
        let http = sharedHTTP
        let ids = ["dQw4w9WgXcQ", "FGBhQbmPwH8", "fa5IWHDbftI"]
        var working = 0
        for client in [PlayerClient.visionOS, .iosProducer, .androidVR, .ios] {
            var row: [String] = []
            for id in ids {
                // Each client alone, with its own visitor id (as the app runs it).
                let resolver = InnerTubeStreamResolver(http: http, settings: MemoryKV(), clock: SystemClock(), random: SystemRandom(), ladder: [client])
                do {
                    let r = try await resolver.resolve(videoId: id, level: .high, options: .default)
                    let check = try await Self.rangeCheck(r, http: http)
                    let fullOK = check.mid.map { $0 == 206 } ?? true
                    row.append("\(id)=itag\(r.itag)/\(fullOK ? "bytes ok" : "403 past 1MiB(\(check.mid ?? 0))")")
                    if fullOK { working += 1 }
                } catch {
                    row.append("\(id)=\(YTPError.wrap(error).message.prefix(60))")
                }
            }
            say("matrix \(client.clientName) \(client.clientVersion): \(row.joined(separator: ", "))")
        }
        #expect(working > 0)
    }
}
