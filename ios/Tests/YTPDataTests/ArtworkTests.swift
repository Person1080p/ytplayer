import Foundation
import Testing
import YTPCore
@testable import YTPData

private let itunesJSON = """
{"resultCount":2,"results":[
 {"collectionName":"Random Access Memories","artistName":"Daft Punk","artworkUrl100":"https://is1-ssl.mzstatic.com/image/thumb/Music/ab/cd/source/100x100bb.jpg"},
 {"collectionName":"Random Access Memories (Drum Edition)","artistName":"Someone Else","artworkUrl100":"https://is1-ssl.mzstatic.com/image/thumb/Music/zz/source/100x100bb.jpg"}]}
"""
private let itunesSongJSON = """
{"results":[{"trackName":"Wrong Song","artistName":"Nobody","artworkUrl100":"https://x/y/100x100bb.jpg"}]}
"""
private let deezerJSON = """
{"data":[{"title":"Get Lucky","artist":{"name":"Daft Punk"},"album":{"title":"Random Access Memories","cover_xl":"https://cdn-images.dzcdn.net/images/cover/abc123/1000x1000-000000-80-0-0.jpg"}},
 {"title":"Get Lucky (Radio Edit)","artist":{"name":"Cover Band"},"album":{"title":"Hits","cover_xl":"https://cdn-images.dzcdn.net/images/cover//1000x1000-000000-80-0-0.jpg"}}]}
"""
private let mbReleaseJSON = """
{"releases":[{"id":"11111111-2222-3333-4444-555555555555","title":"Random Access Memories","artist-credit":[{"name":"Daft Punk","artist":{"name":"Daft Punk"}}]}]}
"""
private let mbRecordingJSON = """
{"recordings":[{"title":"Get Lucky","artist-credit":[{"name":"Daft Punk"}],"releases":[{"id":"aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"}]}]}
"""
private let lastfmJSON = """
{"album":{"name":"Random Access Memories","artist":"Daft Punk","image":[
 {"#text":"https://lastfm.freetls.fastly.net/i/u/34s/abc.png","size":"small"},
 {"#text":"https://lastfm.freetls.fastly.net/i/u/300x300/abc.png","size":"extralarge"},
 {"#text":"https://lastfm.freetls.fastly.net/i/u/300x300/2a96cbd8b46e442fc41c2b86b821562f.png","size":"mega"}]}}
"""

private func json(_ s: String) -> JSONValue { try! JSONValue.parse(Data(s.utf8)) }
private let ram = ArtworkQuery(artist: "Daft Punk", album: "Random Access Memories", title: "Get Lucky", duration: 369)

@Suite struct ArtworkTextTests {
    @Test func normalisesTitles() {
        #expect(ArtworkText.normalize("Get Lucky (Official Video) [eW7Tc3Fv9Xk]") == "get lucky")
        #expect(ArtworkText.normalize("Song feat. Someone") == "song")
        #expect(ArtworkText.normalize("Album (Deluxe Edition)") == "album")
        #expect(ArtworkText.normalize("Track - 2011 Remaster") == "track")
        #expect(ArtworkText.primaryArtist("Daft Punk, Pharrell Williams") == "daft punk")
    }

    @Test func keyUsesAlbumOrTitleForSingles() {
        #expect(ram.key == "a|daft punk|random access memories")
        #expect(ArtworkQuery(artist: "Daft Punk", album: "Get Lucky", title: "Get Lucky").key == "t|daft punk|get lucky")
        #expect(ArtworkQuery(artist: "Daft Punk", album: nil, title: "Get Lucky (Official Video)").key == "t|daft punk|get lucky")
    }

    @Test func confidenceRejectsWrongCovers() {
        let right = ArtworkText.confidence(query: ram, candidateArtist: "Daft Punk", candidateName: "Random Access Memories", albumLookup: true)
        let wrong = ArtworkText.confidence(query: ram, candidateArtist: "Someone Else", candidateName: "Another Album", albumLookup: true)
        #expect(right >= ArtworkText.minimumConfidence)
        #expect(wrong < ArtworkText.minimumConfidence)
    }
}

@Suite struct ArtworkProviderParsingTests {
    @Test func itunesUpscalesAndPicksTheRightArtist() {
        let m = ITunesArtworkProvider.best(json(itunesJSON), ram, albumLookup: true)
        #expect(m?.url == "https://is1-ssl.mzstatic.com/image/thumb/Music/ab/cd/source/1200x1200bb.jpg")
        #expect((m?.confidence ?? 0) >= ArtworkText.minimumConfidence)
        let bad = ITunesArtworkProvider.best(json(itunesSongJSON), ArtworkQuery(artist: "Daft Punk", album: nil, title: "Get Lucky"), albumLookup: false)
        #expect((bad?.confidence ?? 0) < ArtworkText.minimumConfidence)
    }

    @Test func deezerSkipsEmptyCovers() {
        let m = DeezerArtworkProvider.best(json(deezerJSON), ram)
        #expect(m?.url.contains("/cover/abc123/") == true)
        #expect((m?.confidence ?? 0) >= ArtworkText.minimumConfidence)
    }

    @Test func musicBrainzCandidates() {
        let album = CoverArtArchiveProvider.candidates(json(mbReleaseJSON), ram, albumLookup: true)
        #expect(album.first?.mbid == "11111111-2222-3333-4444-555555555555")
        let single = ArtworkQuery(artist: "Daft Punk", album: nil, title: "Get Lucky")
        let rec = CoverArtArchiveProvider.candidates(json(mbRecordingJSON), single, albumLookup: false)
        #expect(rec.first?.mbid == "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")
        #expect((rec.first?.confidence ?? 0) >= ArtworkText.minimumConfidence)
    }

    @Test func coverArtArchiveUsesUserAgentAndFront1200() async throws {
        let http = FakeHTTP()
        http.handler = { req in
            if req.url.host == "musicbrainz.org" { return FakeHTTP.json(mbReleaseJSON) }
            return HTTPResponse(status: 200)
        }
        let m = try await CoverArtArchiveProvider(http: http, interval: 0).find(ram)
        #expect(m?.url == "https://coverartarchive.org/release/11111111-2222-3333-4444-555555555555/front-1200")
        let ua = http.requests.first?.headers["User-Agent"] ?? ""
        #expect(ua.contains("https://github.com/Person1080p/ytplayer"))
        #expect(!ua.contains("@"))
    }

    @Test func lastFmSkipsThePlaceholderStar() {
        let m = LastFmArtworkProvider.parse(json(lastfmJSON)["album"], ram, name: "Random Access Memories", albumLookup: true)
        #expect(m?.url == "https://lastfm.freetls.fastly.net/i/u/300x300/abc.png")
        let onlyStar = json("""
        {"image":[{"#text":"https://x/2a96cbd8b46e442fc41c2b86b821562f.png","size":"large"},{"#text":"","size":"small"}]}
        """)
        #expect(LastFmArtworkProvider.bestImage(onlyStar["image"]) == nil)
    }
}

private struct StubProvider: ArtworkProvider {
    let id: ArtworkSourceID
    let result: ArtworkMatch?
    var fail = false
    let counter: Counter
    func find(_ query: ArtworkQuery) async throws -> ArtworkMatch? {
        counter.hit(id)
        if fail { throw YTPError.network("offline") }
        return result
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [ArtworkSourceID] = []
    func hit(_ id: ArtworkSourceID) { lock.withLock { calls.append(id) } }
    var all: [ArtworkSourceID] { lock.withLock { calls } }
}

@Suite struct ArtworkServiceTests {
    private func make(_ specs: [(ArtworkSourceID, ArtworkMatch?, Bool)]) throws -> (ArtworkService, Counter, any KeyValueStore, ManualClock) {
        let clock = ManualClock()
        let store = try DataStore(url: nil, clock: clock)
        let counter = Counter()
        let providers = specs.map { StubProvider(id: $0.0, result: $0.1, fail: $0.2, counter: counter) }
        return (ArtworkService(settings: store.settings, store: ArtworkStore(db: store.db, clock: clock), providers: providers),
                counter, store.settings, clock)
    }
    private let track = Track(videoId: "dQw4w9WgXcQ", title: "Get Lucky", artist: "Daft Punk", album: "Random Access Memories",
                              thumbnail: "https://i.ytimg.com/vi/x/hq.jpg")

    @Test func walksInOrderAndTakesFirstConfidentMatch() async throws {
        let (s, c, _, _) = try make([(.plex, nil, false), (.itunes, ArtworkMatch(url: "https://low", confidence: 0.3), false),
                                     (.deezer, ArtworkMatch(url: "https://deezer/cover", confidence: 0.9), false),
                                     (.coverart, ArtworkMatch(url: "https://caa", confidence: 1), false)])
        #expect(await s.resolve(track) == "https://deezer/cover")
        #expect(c.all == [.plex, .itunes, .deezer])
    }

    @Test func toggleOffAndReorderChangeTheWalk() async throws {
        let (s, c, kv, _) = try make([(.itunes, ArtworkMatch(url: "https://it", confidence: 0.9), false),
                                      (.deezer, ArtworkMatch(url: "https://dz", confidence: 0.9), false)])
        var list = ArtworkSources.load(kv)
        list = list.map { var p = $0; if p.id == .itunes { p.on = false }; return p }
        ArtworkSources.save(list, kv)
        #expect(await s.resolve(track) == "https://dz")
        #expect(c.all == [.deezer])
        // Re-enabling and moving iTunes first re-resolves (the cached result belongs to the old order).
        var l2 = ArtworkSources.load(kv)
        l2.sort { ($0.id == .itunes ? 0 : 1) < ($1.id == .itunes ? 0 : 1) }
        l2 = l2.map { var p = $0; p.on = true; return p }
        ArtworkSources.save(l2, kv)
        #expect(s.cached(for: track) == nil)
        #expect(await s.resolve(track) == "https://it")
    }

    @Test func youtubeEndsTheWalkAndCannotBeDisabled() async throws {
        let (s, c, kv, _) = try make([(.itunes, ArtworkMatch(url: "https://it", confidence: 0.9), false)])
        var list = ArtworkSources.load(kv)
        list.removeAll { $0.id == .youtube }
        list.insert(ArtworkSourcePref(id: .youtube, on: false), at: 0)
        #expect(ArtworkSources.load(kv).first { $0.id == .youtube }?.on == true)
        ArtworkSources.save(list, kv)
        #expect(ArtworkSources.walk(ArtworkSources.load(kv)) == [.youtube])
        #expect(await s.resolve(track) == nil)   // nil = keep the YouTube thumbnail
        #expect(c.all.isEmpty)
    }

    @Test func cachesPerAlbumAndNegativeCachesForAWeek() async throws {
        let (s, c, _, clock) = try make([(.itunes, ArtworkMatch(url: "https://it", confidence: 0.9), false)])
        _ = await s.resolve(track)
        var other = track; other.videoId = "aaaaaaaaaaa"; other.title = "Instant Crush"
        #expect(await s.resolve(other) == "https://it")      // same album: from the cache
        #expect(c.all.count == 1)

        let (m, mc, _, mclock) = try make([(.itunes, nil, false)])
        #expect(await m.resolve(track) == nil)
        #expect(await m.resolve(track) == nil)
        #expect(mc.all.count == 1)                            // the miss is remembered
        mclock.advance(Double(ArtworkStore.missTTL + 60))
        _ = await m.resolve(track)
        #expect(mc.all.count == 2)
        _ = clock
    }

    @Test func transportFailuresAreNotRemembered() async throws {
        let (s, c, _, _) = try make([(.itunes, nil, true)])
        #expect(await s.resolve(track) == nil)
        #expect(await s.resolve(track) == nil)
        #expect(c.all.count == 2)
    }

    @Test func ownLibraryCoversAndClearCache() async throws {
        let (s, c, _, _) = try make([(.itunes, ArtworkMatch(url: "https://it", confidence: 0.9), false)])
        var plex = track; plex.videoId = "plex_123"; plex.thumbnail = "ytp-plex:///library/metadata/1/thumb"
        #expect(await s.resolve(plex) == nil)
        #expect(c.all.isEmpty)
        _ = await s.resolve(track)
        #expect(s.cachedCount() == 1)
        s.clearCache()
        #expect(s.cached(for: track) == nil)
    }

    @Test func highPriorityJumpsAheadOfQueuedLowPriorityWork() async throws {
        final class OrderLog: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [String] = []
            func record(_ name: String) { lock.withLock { items.append(name) } }
            var all: [String] { lock.withLock { items } }
        }
        actor Gate {
            private var cont: CheckedContinuation<Void, Never>?
            private var opened = false
            func wait() async {
                if opened { return }
                await withCheckedContinuation { cont = $0 }
            }
            func open() {
                opened = true
                cont?.resume()
                cont = nil
            }
        }
        let slots = ArtworkSlots(limit: 1)
        let log = OrderLog()
        let entered = Gate()
        let release = Gate()
        let hold = Task {
            await slots.run(priority: .low) {
                log.record("first")
                await entered.open()
                await release.wait()
                return "first"
            }
        }
        await entered.wait()
        let low = Task {
            await slots.run(priority: .low) {
                log.record("low")
                return "low"
            }
        }
        while await slots.waitingCount < 1 { try await Task.sleep(nanoseconds: 2_000_000) }
        let high = Task {
            await slots.run(priority: .high) {
                log.record("high")
                return "high"
            }
        }
        while await slots.waitingCount < 2 { try await Task.sleep(nanoseconds: 2_000_000) }
        await release.open()
        _ = await (hold.value, low.value, high.value)
        #expect(log.all == ["first", "high", "low"])
    }
}

/// `YTP_LIVE=1 swift test --filter ArtworkLive`: three well-known albums through each real provider.
private let live = ProcessInfo.processInfo.environment["YTP_LIVE"] == "1"

@Suite(.serialized, .enabled(if: live)) struct ArtworkLiveTests {
    private let albums = [
        ArtworkQuery(artist: "Daft Punk", album: "Random Access Memories", title: "Get Lucky"),
        ArtworkQuery(artist: "Radiohead", album: "OK Computer", title: "Paranoid Android"),
        ArtworkQuery(artist: "Pink Floyd", album: "The Dark Side of the Moon", title: "Money"),
    ]

    @Test func iTunes() async throws { try await run(ITunesArtworkProvider(http: URLSessionTransport())) }
    @Test func deezer() async throws { try await run(DeezerArtworkProvider(http: URLSessionTransport())) }
    @Test func coverArtArchive() async throws { try await run(CoverArtArchiveProvider(http: URLSessionTransport())) }

    private func run(_ p: any ArtworkProvider) async throws {
        for q in albums {
            let m = try await p.find(q)
            print("[artwork] \(p.id.rawValue) \(q.album ?? "") -> \(m?.url ?? "none") \(m?.confidence ?? 0)")
            #expect(m != nil && m!.confidence >= ArtworkText.minimumConfidence)
        }
    }
}
