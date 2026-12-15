import Foundation
import Testing
import YTPCore
@testable import YTPData

@Suite("LRC parser")
struct LRCParserTests {
    @Test func basicAndMultipleTimestamps() {
        let p = LRCParser.parse("[ar:Someone]\n[length: 3:45]\n[00:12.50]Hello\n[00:05.00][01:00.25]Chorus\n[00:20]\n\n")
        #expect(p.length == 225)
        #expect(p.lines.map(\.text) == ["Chorus", "Hello", "", "Chorus"])
        #expect(p.lines.map(\.time) == [5, 12.5, 20, 60.25])
    }

    @Test func offsetShiftsEarlier() {
        let p = LRCParser.parse("[offset:+500]\n[00:10.00]a\n[00:00.20]b")
        #expect(p.lines.map(\.time) == [0, 9.5])
        #expect(LRCParser.parse("[offset:-1000]\n[00:10.00]a").lines.first?.time == 11)
    }

    @Test func malformedLinesAreSkipped() {
        let p = LRCParser.parse("garbage\n[xx:yy]nope\n[00:3x]bad\n[1:02.5]ok\n[00:07.123]  spaced  \r\n[00:08.00]<00:08.00>word <00:08.50>tags")
        #expect(p.lines.map(\.text) == ["spaced", "word tags", "ok"])
        #expect(p.lines[2].time == 62.5)
        #expect(p.lines[0].time == 7.123)
        #expect(LRCParser.parse("").lines.isEmpty)
    }

    @Test func hoursAndLeadingBlankRun() {
        let p = LRCParser.parse("[00:00.00]\n[01:02:03.5]late")
        #expect(p.lines.count == 1)
        #expect(p.lines[0].time == 3723.5)
    }

    @Test func currentLineBinarySearch() {
        let lines = [LyricLine(time: 5, text: "a"), LyricLine(time: 10, text: "b"), LyricLine(time: 10, text: "c"), LyricLine(time: 30, text: "d")]
        #expect(LyricsLookup.currentLine(in: lines, at: 0) == nil)
        #expect(LyricsLookup.currentLine(in: lines, at: 5) == 0)
        #expect(LyricsLookup.currentLine(in: lines, at: 9.99) == 0)
        #expect(LyricsLookup.currentLine(in: lines, at: 10) == 2)
        #expect(LyricsLookup.currentLine(in: lines, at: 999) == 3)
        #expect(LyricsLookup.currentLine(in: [], at: 3) == nil)
    }
}

@Suite("Lyrics matching")
struct LyricsMatchingTests {
    @Test func cleansTitlesAndArtists() {
        #expect(LyricsMatching.cleanTitle("Song Name (Official Video) [HD]") == "Song Name")
        #expect(LyricsMatching.cleanTitle("Song Name (feat. Other) - Remastered 2011") == "Song Name")
        #expect(LyricsMatching.cleanTitle("Song Name ft. Someone") == "Song Name")
        #expect(LyricsMatching.cleanTitle("Song (Part 2)") == "Song (Part 2)")
        #expect(LyricsMatching.cleanArtist("Artist - Topic") == "Artist")
        #expect(LyricsMatching.cleanArtist("A, B") == "A")
        #expect(LyricsMatching.cleanArtist("ArtistVEVO") == "Artist")
        let n = LyricsMatching.normalized(LyricsQuery(videoId: "x", title: "Rick Astley - Never Gonna Give You Up (Official Music Video)", artist: "Rick Astley"))
        #expect(n.title == "Never Gonna Give You Up")
    }

    @Test func durationTolerance() {
        #expect(LyricsMatching.durationMatches(213, 215.9))
        #expect(!LyricsMatching.durationMatches(213, 217))
        #expect(LyricsMatching.durationMatches(nil, 200))
    }

    @Test func picksTheRightSearchResult() throws {
        let data = try Fixture.data("lrclib-search.json")
        let q = LyricsQuery(videoId: "dQw4w9WgXcQ", title: "Never Gonna Give You Up (Official Video)", artist: "Rick Astley", duration: 213)
        let l = LRCLibProvider.parseSearch(data, for: q)
        // #4: synced, within 3 s, right artist. Not the live cut, not another artist, not the instrumental.
        #expect(l?.isSynced == true)
        #expect(l?.lines.first?.text == "synced line")
        #expect(LRCLibProvider.parseSearch(data, for: LyricsQuery(videoId: "x", title: "Never Gonna Give You Up", artist: "Rick Astley", duration: 400)) == nil)
    }
}

@Suite("LRCLIB provider, cache and service")
struct LyricsServiceTests {
    @Test func getResponseParses() throws {
        let l = LRCLibProvider.parseRecord(try Fixture.data("lrclib-get.json"))
        #expect(l?.lines.count == 2)
        #expect(l?.lines[0].time == 18.75)
        #expect(l?.plain?.hasPrefix("We're no strangers") == true)
        #expect(l?.credit == "Lyrics: LRCLIB")
    }

    @Test func getThenSearchFallbackAndUserAgent() async throws {
        let http = FakeHTTP()
        let search = try Fixture.data("lrclib-search.json")
        http.handler = { req in
            req.url.path == "/api/get" ? HTTPResponse(status: 404, body: Data("{\"statusCode\":404}".utf8)) : HTTPResponse(status: 200, body: search)
        }
        let p = LRCLibProvider(http: http, appVersion: "9.9")
        let l = try await p.lyrics(for: LyricsQuery(videoId: "v", title: "Never Gonna Give You Up", artist: "Rick Astley - Topic", album: "Whenever", duration: 213))
        #expect(l?.isSynced == true)
        #expect(http.requests.map(\.url.path) == ["/api/get", "/api/search"])
        let first = http.requests[0]
        #expect(first.headers["User-Agent"] == "YTP-Music/9.9 (https://github.com/Person1080p/ytplayer)")
        let items = URLComponents(url: first.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(items.first { $0.name == "artist_name" }?.value == "Rick Astley")
        #expect(items.first { $0.name == "duration" }?.value == "213")
    }

    @Test func serverErrorThrows() async {
        let http = FakeHTTP()
        http.handler = { _ in HTTPResponse(status: 503) }
        await #expect(throws: YTPError.self) { _ = try await LRCLibProvider(http: http).lyrics(for: LyricsQuery(videoId: "v", title: "T", artist: "A")) }
    }

    final class StubProvider: LyricsProvider, @unchecked Sendable {
        private let lock = NSLock()
        private var _calls = 0
        var calls: Int { lock.withLock { _calls } }
        let result: Result<Lyrics?, YTPError>
        init(_ r: Result<Lyrics?, YTPError>) { result = r }
        func lyrics(for query: LyricsQuery) async throws -> Lyrics? { lock.withLock { _calls += 1 }; return try result.get() }
    }

    func make(primary: StubProvider, fallback: StubProvider?, clock: ManualClock = ManualClock()) throws -> (LyricsService, LyricsCache) {
        let cache = LyricsCache(db: try SQLiteDatabase(path: nil), clock: clock)
        return (LyricsService(primary: primary, fallback: fallback, cache: cache), cache)
    }

    @Test func cachesFoundAndNegativeResults() async throws {
        let found = Lyrics(lines: [LyricLine(time: 1, text: "x")], source: .lrclib, credit: "Lyrics: LRCLIB")
        let clock = ManualClock()
        let a = StubProvider(.success(found))
        let (svc, _) = try make(primary: a, fallback: nil, clock: clock)
        let t = T("aaaaaaaaaaa")
        #expect(await svc.lyrics(for: t, allowYouTube: false) == .found(found))
        #expect(await svc.lyrics(for: t, allowYouTube: false) == .found(found))
        #expect(a.calls == 1)
        #expect(svc.cached(t) == .found(found))

        let none = StubProvider(.success(nil))
        let (svc2, _) = try make(primary: none, fallback: nil, clock: clock)
        #expect(await svc2.lyrics(for: t, allowYouTube: false) == .notFound)
        #expect(await svc2.lyrics(for: t, allowYouTube: false) == .notFound)
        #expect(none.calls == 1)                       // negative cache
        clock.advance(Double(LyricsCache.missTTL + 1))
        _ = await svc2.lyrics(for: t, allowYouTube: false)
        #expect(none.calls == 2)                       // expired
    }

    @Test func youTubeFallbackOnlyWhenAllowedAndOnce() async throws {
        let yt = Lyrics(plain: "text", source: .youtubeMusic, credit: "Source: LyricFind")
        let p = StubProvider(.success(nil)), f = StubProvider(.success(yt))
        let (svc, _) = try make(primary: p, fallback: f)
        let t = T("aaaaaaaaaaa")
        #expect(await svc.lyrics(for: t, allowYouTube: false) == .notFound)     // prefetch: no YouTube
        #expect(f.calls == 0)
        #expect(await svc.lyrics(for: t, allowYouTube: true) == .found(yt))     // view open: the miss is retried via YouTube only
        #expect(f.calls == 1 && p.calls == 1)
        #expect(await svc.lyrics(for: t, allowYouTube: true) == .found(yt))
        #expect(f.calls == 1)
    }

    @Test func offlineIsNotCached() async throws {
        let p = StubProvider(.failure(.network("down")))
        let (svc, cache) = try make(primary: p, fallback: nil)
        let t = T("aaaaaaaaaaa")
        #expect(await svc.lyrics(for: t, allowYouTube: true) == .offline)
        #expect(cache.entry(t.videoId) == nil)
    }
}

@Suite("Lyrics live", .enabled(if: ProcessInfo.processInfo.environment["YTP_LIVE"] == "1"))
struct LyricsLiveTests {
    @Test func syncedLyricsForTwoWellKnownSongs() async throws {
        let p = LRCLibProvider(http: URLSessionTransport())
        for (title, artist, album, dur) in [("Never Gonna Give You Up", "Rick Astley", "Whenever You Need Somebody", 213),
                                            ("Bohemian Rhapsody", "Queen", "A Night at the Opera", 355)] {
            let l = try await p.lyrics(for: LyricsQuery(videoId: "x", title: title, artist: artist, album: album, duration: dur))
            #expect(l?.isSynced == true, "\(title)")
            #expect((l?.lines.count ?? 0) > 20, "\(title)")
            try await Task.sleep(for: .milliseconds(400))
        }
    }
}
