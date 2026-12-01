import Foundation
import Testing
import YTPCore
import YTPData
import YTPPlayback
import YTPYouTube

// Offline simulation of a typical session through the real stack (YouTubeStack + DataServices +
// PlaybackSourceResolver) against a fake YouTube that counts every request by endpoint (docs/YOUTUBE-BUDGET.md).
// The player engine and the UI are app-only, so their YouTube-relevant behaviour is replayed here:
// the engine resolves the current song on load, warms the next one 8 s in, preloads it 30 s before the end and
// adopts the preloaded item (no resolve), and reports start/progress (15 s)/end; Search fires per the UI's
// debounce policy.

// MARK: - Fake YouTube

/// Answers InnerTube / player / history / sts / Last.fm requests with small synthetic responses and records
/// each one with its simulated time.
final class SimYouTube: HTTPTransport, @unchecked Sendable {
    struct Hit: Sendable { let label: String; let at: Double; let youtube: Bool }

    private let lock = NSLock()
    private var hits: [Hit] = []
    let clock: ManualClock
    /// When set, YouTube refuses everything: InnerTube and plain GETs answer 429, `/player` resolves the bot check.
    private var _blocked = false
    var blocked: Bool {
        get { lock.withLock { _blocked } }
        set { lock.withLock { _blocked = newValue } }
    }

    init(clock: ManualClock) { self.clock = clock }

    var all: [Hit] { lock.withLock { hits } }
    var youtubeHits: [Hit] { all.filter(\.youtube) }
    func counts() -> [String: Int] { Dictionary(grouping: youtubeHits, by: \.label).mapValues(\.count) }
    func reset() { lock.withLock { hits.removeAll() } }

    /// Most YouTube requests inside any window of `seconds`.
    func maxIn(window seconds: Double) -> Int {
        let times = youtubeHits.map(\.at).sorted()
        var best = 0, j = 0
        for i in times.indices {
            while times[i] - times[j] >= seconds { j += 1 }
            best = max(best, i - j + 1)
        }
        return best
    }

    func send(_ r: HTTPRequest) async throws -> HTTPResponse {
        let (label, isYT, resp) = answer(r)
        lock.withLock { hits.append(Hit(label: label, at: clock.now().timeIntervalSince1970, youtube: isYT)) }
        return resp
    }

    // MARK: Routing

    private func answer(_ r: HTTPRequest) -> (String, Bool, HTTPResponse) {
        let url = r.url.absoluteString
        let body = (try? JSONValue.parse(r.body ?? Data())) ?? .null
        if url.contains("audioscrobbler.com") { return ("lastfm", false, lastfm(r)) }
        if url.contains("googlevideo.com") { return ("googlevideo", false, HTTPResponse(status: 206, body: Data([0]))) }
        if url.hasPrefix("https://www.youtube.com/youtubei/v1/player") {
            let vid = body["videoId"]?.stringValue ?? "xxxxxxxxxxx"
            return ("player:resolve", true, json(blocked ? botCheck() : resolvePlayer(vid)))
        }
        if blocked { return ("refused", true, HTTPResponse(status: 429)) }
        if url.contains("/api/stats/") { return ("history:stats-ping", true, HTTPResponse(status: 204)) }
        if url.hasPrefix("https://music.youtube.com/youtubei/v1/") {
            let endpoint = String(url.dropFirst("https://music.youtube.com/youtubei/v1/".count).prefix { $0 != "?" })
            switch endpoint {
            case "browse":
                if let token = body["continuation"]?.stringValue { return ("browse:continuation", true, json(homePage(token: token))) }
                let id = body["browseId"]?.stringValue ?? ""
                if id == "FEmusic_home" { return ("browse:home", true, json(homePage(token: nil))) }
                if id.hasPrefix("MPRE") { return ("browse:album", true, json(album(id))) }
                return ("browse:other", true, json(album(id)))
            case "search":
                return ("search", true, json(search(body["query"]?.stringValue ?? "")))
            case "next":
                if let token = body["continuation"]?.stringValue { return ("next:continuation", true, json(radioPage(token: token))) }
                return ("next", true, json(radioPage(seed: body["videoId"]?.stringValue ?? body["playlistId"]?.stringValue ?? "x")))
            case "player":
                return ("player:history", true, json(remixPlayer(body["videoId"]?.stringValue ?? "")))
            default:
                return (endpoint, true, json(["responseContext": [:]]))
            }
        }
        if url == "https://music.youtube.com/" {
            return ("sts:page", true, HTTPResponse(status: 200, body: Data(#"<script>{"jsUrl":"/s/player/abc/base.js"}</script>"#.utf8)))
        }
        if url.hasPrefix("https://music.youtube.com/s/player/") {
            return ("sts:script", true, HTTPResponse(status: 200, body: Data("var x={signatureTimestamp:20400}".utf8)))
        }
        return ("other:\(r.url.host ?? "")", true, HTTPResponse(status: 404))
    }

    private func json(_ v: JSONValue) -> HTTPResponse { HTTPResponse(status: 200, body: v.encoded()) }

    // MARK: Synthetic pages

    static func vid(_ seed: String) -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        var h = UInt64(14_695_981_039_346_656_037)
        for b in seed.utf8 { h = (h ^ UInt64(b)) &* 1_099_511_628_211 }
        return String((0..<11).map { i in alphabet[Int((h >> (UInt64(i) * 5)) & 63)] })
    }

    private func runs(_ parts: [(String, String?)]) -> JSONValue {
        .object(["runs": .array(parts.map { text, page in
            var o: [String: JSONValue] = ["text": .string(text)]
            if let page {
                o["navigationEndpoint"] = ["browseEndpoint": ["browseId": "UCxyz", "browseEndpointContextSupportedConfigs":
                    ["browseEndpointContextMusicConfig": ["pageType": .string(page)]]]]
            }
            return .object(o)
        })])
    }

    private func row(_ vid: String, _ title: String, _ artist: String) -> JSONValue {
        ["musicResponsiveListItemRenderer": [
            "playlistItemData": ["videoId": .string(vid)],
            "flexColumns": [
                ["musicResponsiveListItemFlexColumnRenderer": ["text": runs([(title, nil)])]],
                ["musicResponsiveListItemFlexColumnRenderer": ["text": runs([(artist, "MUSIC_PAGE_TYPE_ARTIST"), (" • ", nil), ("3:30", nil)])]],
            ],
        ]]
    }

    private func twoRow(_ vid: String, _ title: String, _ artist: String) -> JSONValue {
        ["musicTwoRowItemRenderer": [
            "title": runs([(title, nil)]),
            "subtitle": runs([(artist, "MUSIC_PAGE_TYPE_ARTIST")]),
            "navigationEndpoint": ["watchEndpoint": ["videoId": .string(vid)]],
        ]]
    }

    private func panel(_ vid: String, _ title: String, _ artist: String) -> JSONValue {
        ["playlistPanelVideoRenderer": [
            "videoId": .string(vid), "title": runs([(title, nil)]),
            "longBylineText": runs([(artist, "MUSIC_PAGE_TYPE_ARTIST")]),
            "lengthText": runs([("3:30", nil)]),
        ]]
    }

    private func homePage(token: String?) -> JSONValue {
        let page = token.flatMap { Int($0.dropFirst(4)) } ?? 1
        let shelves: [JSONValue] = (0..<4).map { s in
            ["musicCarouselShelfRenderer": [
                "header": ["musicCarouselShelfBasicHeaderRenderer": ["title": runs([("Shelf \(page).\(s)", nil)])]],
                "contents": .array((0..<8).map { i in twoRow(Self.vid("home\(page).\(s).\(i)"), "Home song \(page).\(s).\(i)", "Home artist \(s)") }),
            ]]
        }
        let next: JSONValue = ["continuations": [["nextContinuationData": ["continuation": .string("HOME\(page + 1)")]]]]
        if token == nil {
            var list = next.objectValue ?? [:]
            list["contents"] = .array(shelves)
            return ["responseContext": ["visitorData": "VISITOR1"],
                    "contents": ["singleColumnBrowseResultsRenderer": ["tabs": [["tabRenderer": ["content": ["sectionListRenderer": .object(list)]]]]]]]
        }
        var list = page < 6 ? (next.objectValue ?? [:]) : [:]
        list["contents"] = .array(shelves)
        return ["continuationContents": ["sectionListContinuation": .object(list)]]
    }

    private func search(_ q: String) -> JSONValue {
        // Deferred-resolver queries for Last.fm songs ("LF Artist N LF Song N") find exactly that song.
        var rows: [JSONValue] = []
        if q.hasPrefix("LF Artist "), let r = q.range(of: " LF Song ") {
            let artist = String(q[..<r.lowerBound]), title = "LF Song " + q[r.upperBound...]
            rows.append(row(Self.vid("lf:\(artist)|\(title)"), title, artist))
        }
        for i in 0..<10 { rows.append(row(Self.vid("search:\(q):\(i)"), "Result \(i) for \(q)", "Search artist \(i)")) }
        return ["contents": ["tabbedSearchResultsRenderer": ["tabs": [["tabRenderer": ["content": ["sectionListRenderer": ["contents": [
            ["musicShelfRenderer": ["contents": .array(rows)]]]]]]]]]]]
    }

    private func radioPage(seed: String) -> JSONValue { radioPage(seed: seed, page: 0) }

    private func radioPage(token: String) -> JSONValue {
        let parts = token.split(separator: "|")
        return radioPage(seed: String(parts.first ?? "x"), page: Int(parts.last ?? "1") ?? 1)
    }

    private func radioPage(seed: String, page: Int) -> JSONValue {
        let items: [JSONValue] = (0..<25).map { i in panel(Self.vid("radio:\(seed):\(page):\(i)"), "Radio song \(page).\(i)", "Radio artist \(i)") }
        var renderer: [String: JSONValue] = ["contents": .array(items)]
        if page < 3 { renderer["continuations"] = [["nextRadioContinuationData": ["continuation": .string("\(seed)|\(page + 1)")]]] }
        if page == 0 {
            return ["contents": ["singleColumnMusicWatchNextResultsRenderer": ["tabbedRenderer": ["watchNextTabbedResultsRenderer": ["tabs": [
                ["tabRenderer": ["content": ["musicQueueRenderer": ["content": ["playlistPanelRenderer": .object(renderer)]]]]]]]]]]]
        }
        return ["continuationContents": ["playlistPanelContinuation": .object(renderer)]]
    }

    private func album(_ id: String) -> JSONValue {
        ["header": ["musicResponsiveHeaderRenderer": ["title": runs([("Album \(id)", nil)]), "straplineTextOne": runs([("Album artist", "MUSIC_PAGE_TYPE_ARTIST")])]],
         "contents": ["twoColumnBrowseResultsRenderer": ["secondaryContents": ["sectionListRenderer": ["contents": [
            ["musicShelfRenderer": ["contents": .array((0..<12).map { i in row(Self.vid("album:\(id):\(i)"), "Album song \(i)", "") })]]]]]]]]
    }

    private func resolvePlayer(_ vid: String) -> JSONValue {
        let expire = Int(clock.now().timeIntervalSince1970) + 21_600
        return ["responseContext": ["visitorData": "RESOLVERVISITOR"],
                "playabilityStatus": ["status": "OK"],
                "videoDetails": ["videoId": .string(vid), "title": "T", "author": "A", "lengthSeconds": "210"],
                "streamingData": ["expiresInSeconds": "21540", "adaptiveFormats": [[
                    "itag": 140, "url": .string("https://rr1---sn-abc.googlevideo.com/videoplayback?expire=\(expire)&id=\(vid)"),
                    "mimeType": "audio/mp4; codecs=\"mp4a.40.2\"", "bitrate": 130_000, "averageBitrate": 129_000,
                    "contentLength": "3400000", "approxDurationMs": "210000", "audioQuality": "AUDIO_QUALITY_MEDIUM",
                ]]]]
    }

    private func botCheck() -> JSONValue {
        ["responseContext": ["visitorData": "RESOLVERVISITOR"],
         "playabilityStatus": ["status": "LOGIN_REQUIRED", "reason": "Sign in to confirm you’re not a bot"]]
    }

    private func remixPlayer(_ vid: String) -> JSONValue {
        ["playabilityStatus": ["status": "OK"],
         "videoDetails": ["videoId": .string(vid), "title": "T", "author": "A - Topic", "lengthSeconds": "210"],
         "playbackTracking": ["videostatsPlaybackUrl": ["baseUrl": .string("https://s.youtube.com/api/stats/playback?docid=\(vid)")]]]
    }

    private func lastfm(_ r: HTTPRequest) -> HTTPResponse {
        let q = r.url.query ?? String(decoding: r.body ?? Data(), as: UTF8.self)
        func tracks(_ prefix: String, _ n: Int) -> JSONValue {
            .array((0..<n).map { i in ["name": .string("LF Song \(prefix)\(i)"), "artist": ["name": .string("LF Artist \(prefix)\(i)")], "match": 0.9] })
        }
        if q.contains("track.getSimilar") {
            let seed = SimYouTube.vid(q).prefix(4)
            return json(["similartracks": ["track": tracks(String(seed), 30)]])
        }
        if q.contains("user.getTopTracks") { return json(["toptracks": ["track": tracks("top", 6)]]) }
        return json([:])
    }
}

// MARK: - Session replay

struct SimSession {
    let clock = ManualClock(Date(timeIntervalSince1970: 1_800_000_000))
    let http: SimYouTube
    let store: DataStore
    let secrets = InMemorySecretStore()
    let yt: YouTubeStack
    let data: DataServices
    let resolver: PlaybackSourceResolver
    let dir: URL

    init(lastfm: Bool) throws {
        http = SimYouTube(clock: clock)
        store = try DataStore(url: nil, clock: clock)
        secrets.setSecret(SecretKey.ytmusicCookie, "SAPISID=abc; __Secure-3PAPISID=abc; SID=x")
        if lastfm {
            secrets.setSecret(SecretKey.lastfmApiKey, "k")
            secrets.setSecret(SecretKey.lastfmApiSecret, "s")
            secrets.setSecret(SecretKey.lastfmSessionKey, "sk")
            store.settings.set(SettingsKey.lastfmUsername, "me")
        }
        let changes = ChangeBroadcaster()
        yt = YouTubeStack(http: http, settings: store.settings, secrets: secrets, cache: store.responseCache, clock: clock,
                          random: SeededRandom(seed: 42), changes: changes)
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ytp-sim-\(UUID().uuidString)")
        let cache = AudioCacheStore(directory: dir, settings: store.settings, clock: clock)
        data = DataServices(store: store, youtube: yt.api, youtubeAuth: yt.auth, audioCache: cache, http: http, secrets: secrets,
                            clock: clock, random: SeededRandom(seed: 9), changes: changes)
        resolver = PlaybackSourceResolver(planner: data.planner, libraries: data.librarySources, folder: SimNoFolder(), cache: cache,
                                          youtube: yt.streams, deferred: data.deferred, missing: data.missing)
        // A returning user: one earlier play, so Home's personal shelves have a seed.
        let prev = Track(videoId: SimYouTube.vid("previous"), title: "Earlier song", artist: "Earlier artist", duration: 200)
        store.tracks.upsert([prev])
        _ = try store.db.execute("INSERT INTO history(video_id, played_at, source, scrobbled, yt_reported, profile) VALUES(?1,?2,'youtube',1,1,'main')",
                                 [prev.videoId, clock.unixNow() - 86_400])
    }

    /// Debounce policy of the Search field (the UI's; replayed here).
    struct TypingPolicy { var debounce: Double; var minChars: Int }

    func settle() async {
        for _ in 0..<50 { await Task.yield() }
        await yt.drainBackground()
        await data.reporter.drain()
        for _ in 0..<50 { await Task.yield() }
    }

    func step(_ seconds: Double) { clock.advance(seconds) }

    /// launch → Home → play a song (radio) → 10 songs autoplay → 3 albums → 5 searches → CarPlay.
    func run(typing: TypingPolicy) async throws {
        // Launch: catch-up jobs; the queue is restored paused (no resolve).
        await data.reporter.retryPending()
        // Home: personal shelves + the feed (the view reloads once more when the status arrives).
        async let personal = try? data.music.discover()
        let feed = try await data.music.home(refresh: false)
        _ = await personal
        _ = try await data.music.home(refresh: false)
        step(5)
        // Tap the first quick pick: radio from it.
        let first = try #require(feed.shelves.first?.items.first?.track)
        _ = try await data.queue.startRadio(from: first)
        try await playSongs(10)
        // Three albums (the collection screen loads the header and the tracks together).
        for i in 0..<3 {
            let id = "MPREb_album\(i)"
            async let info = try? data.music.playlistInfo(id: id)
            _ = try await data.music.playlist(id: id)
            _ = await info
            step(20)
        }
        // Five searches, typed.
        for q in ["daft punk", "radiohead creep", "taylor swift", "the weeknd blinding lights", "lofi beats"] {
            for prefix in Self.firedQueries(q, typing) { _ = try? await data.music.searchAll(prefix, filter: nil) }
            step(15)
        }
        // CarPlay connects: Home tab, Library/Playlists/Queue tabs are local.
        _ = try await data.music.home(refresh: false)
        await settle()
    }

    /// Prefixes for which the Search field's task survives its debounce: 170 ms between keys, a longer pause
    /// after each space (700 ms after the first word, 400 ms after later ones).
    static func firedQueries(_ q: String, _ p: TypingPolicy) -> [String] {
        var out: [String] = []
        let chars = Array(q)
        var words = 0
        for i in chars.indices {
            let typed = String(chars[0...i]).trimmingCharacters(in: .whitespaces)
            let gap: Double
            if i == chars.count - 1 { gap = 10 } else if chars[i + 1] == " " || chars[i] == " " {
                gap = chars[i] == " " ? (words == 1 ? 0.4 : 0.7) : 0.17
            } else { gap = 0.17 }
            if chars[i] == " " { words += 1 }
            if gap >= p.debounce, typed.count >= p.minChars, out.last != typed { out.append(typed) }
        }
        return out
    }

    /// Replays the engine over `n` songs of the queue.
    func playSongs(_ n: Int) async throws {
        var q = await data.queue.current()
        let duration = 210.0
        for i in 0..<n {
            guard let cur = q.current else { break }
            if i == 0 { _ = try? await resolver.resolve(cur.track, budgetKbps: nil) }
            let session = "s\(i)"
            await data.reporter.handle(PlaybackEvent(sessionId: session, track: cur.track, event: .start, position: 0, duration: duration, source: .youtube))
            var t = 0.0
            var warmed = false, preloaded = false
            while t < duration {
                let dt = 1.0
                step(dt)
                t += dt
                let next = q.items.indices.contains(q.index + 1) ? q.items[q.index + 1].track : nil
                if !warmed, t >= 8 {
                    warmed = true
                    if let next { _ = try? await resolver.resolve(next, budgetKbps: nil) }
                }
                if !preloaded, duration - t <= 30 {
                    preloaded = true
                    if let next { _ = try? await resolver.resolve(next, budgetKbps: nil) }
                }
                if Int(t) % 15 == 0 {
                    await data.reporter.handle(PlaybackEvent(sessionId: session, track: cur.track, event: .progress, position: t, duration: duration, source: .youtube))
                }
            }
            await data.reporter.handle(PlaybackEvent(sessionId: session, track: cur.track, event: .end, position: duration, duration: duration, source: .youtube))
            await settle()
            q = (try? await data.queue.setIndex(q.index + 1)) ?? q
            await settle()
            q = await data.queue.current()
        }
    }
}

struct SimNoFolder: FolderAccess {
    func state() async -> FolderState { FolderState(state: .none) }
    func rootURL() async -> URL? { nil }
    func pick(folder url: URL) async throws {}
    func rescan() async {}
    func remove() async {}
}

func describe(_ counts: [String: Int]) -> String {
    counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ") + " | total=\(counts.values.reduce(0, +))"
}

@Suite(.serialized) struct YouTubeBudgetSimulationTests {
    /// The Search field before (350 ms, any length) and after (500 ms, at least 2 characters).
    static let beforeTyping = SimSession.TypingPolicy(debounce: 0.35, minChars: 1)
    static let afterTyping = SimSession.TypingPolicy(debounce: 0.5, minChars: 2)

    /// Measured on the code before the governor (docs/YOUTUBE-BUDGET.md): 59 requests without Last.fm, 103 with,
    /// up to 51 of them inside 10 s.
    @Test(arguments: [false, true]) func typicalSession(lastfm: Bool) async throws {
        let sim = try SimSession(lastfm: lastfm)
        defer { try? FileManager.default.removeItem(at: sim.dir) }
        try await sim.run(typing: Self.afterTyping)
        let c = sim.http.counts()
        print("[budget] lastfm=\(lastfm): \(describe(c)); max/10s=\(sim.http.maxIn(window: 10)) max/60s=\(sim.http.maxIn(window: 60))")
        let total = c.values.reduce(0, +)
        #expect(total <= (lastfm ? 58 : 52))
        // The per-song floor: one resolve per song (+ the next one warmed), one history report per song.
        #expect(c["player:resolve"] == 11)
        #expect(c["player:history"] == 10 && c["history:stats-ping"] == 10)
        // No page-2 prefetch, header + tracks of an album in one request, one radio page per seed.
        #expect(c["browse:continuation"] == nil)
        #expect(c["browse:album"] == 3)
        #expect(c["next:continuation"] == nil)
        // No burst over the governor's limits (6 back to back + 1 per 4 s; ≥ 1.2 s apart).
        #expect(sim.http.maxIn(window: 10) <= 9)
        #expect(sim.http.maxIn(window: 60) <= 21)
        // Grant times (the fake records a request a little later when another sleeper moved the shared clock).
        let grants = await sim.yt.governor.grants.map(\.at)
        #expect(zip(grants.dropFirst(), grants).allSatisfy { $0 - $1 >= 1.2 - 1e-6 })
    }

    /// YouTube starts refusing everything mid-session: the app stops asking within one request per kind,
    /// keeps playing what it has, and recovers once the cooldown is over.
    @Test func blockedMidSession() async throws {
        let sim = try SimSession(lastfm: true)
        defer { try? FileManager.default.removeItem(at: sim.dir) }
        _ = try await sim.data.music.home(refresh: false)
        let first = try #require(try await sim.data.music.home(refresh: false).shelves.first?.items.first?.track)
        _ = try await sim.data.queue.startRadio(from: first)
        try await sim.playSongs(2)
        sim.http.reset()
        sim.http.blocked = true
        let blockStart = sim.clock.now().timeIntervalSince1970
        // 4 songs: song 3 was preloaded before the block; the others fail (with the player's two recoveries each).
        var q = await sim.data.queue.current()
        for _ in 0..<4 {
            guard let cur = q.current else { break }
            for attempt in 0..<3 {
                let opts = ResolveOptions(bypassCache: attempt > 0)
                if (try? await sim.resolver.resolve(cur.track, budgetKbps: nil, options: opts)) != nil { break }
            }
            sim.step(30)
            q = (try? await sim.data.queue.setIndex(q.index + 1)) ?? q
        }
        // The user searches three times and opens an album meanwhile; Home is pulled to refresh.
        for query in ["massive attack", "portishead", "bonobo"] { _ = try? await sim.data.music.searchAll(query, filter: nil) }
        _ = try? await sim.data.music.playlist(id: "MPREb_blocked")
        let home = try await sim.data.music.home(refresh: true) // served from the cache
        #expect(!home.shelves.isEmpty)
        await sim.settle()
        let during = sim.http.youtubeHits.filter { $0.at - blockStart < 60 }.count
        print("[budget] blocked: \(describe(sim.http.counts())) in the first minute=\(during)")
        #expect(during <= 3)
        #expect(await sim.yt.governor.isCoolingDown())
        // Unblocked and the cooldown over: YouTube is asked again.
        sim.http.blocked = false
        sim.step(3600)
        sim.http.reset()
        let r = try await sim.data.music.searchAll("air moon safari", filter: nil)
        #expect(!r.songs.isEmpty)
        #expect(sim.http.counts()["search"] == 1)
    }
}
