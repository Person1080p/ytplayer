import Foundation
import Testing
import YTPCore
import YTPData
import YTPPlayback
import YTPYouTube

/// End-to-end smoke test of the real chain without UI (real YouTube, anonymous). Opt-in: `YTP_LIVE=1 swift test --filter EndToEnd`.
private let live = ProcessInfo.processInfo.environment["YTP_LIVE"] == "1"
private let sharedHTTP = URLSessionTransport()   // one process-wide session (FoundationNetworking on Linux)

private struct NoFolder: FolderAccess {
    func state() async -> FolderState { FolderState(state: .none) }
    func rootURL() async -> URL? { nil }
    func pick(folder url: URL) async throws {}
    func rescan() async {}
    func remove() async {}
}

private struct PrintNotifier: UserNotifying { func toast(_ message: String) { print("[e2e] toast: \(message)") } }

@Suite(.serialized, .enabled(if: live)) struct EndToEndLiveTests {
    @Test func searchPlayResolveRadio() async throws {
        let clock = SystemClock(), random = SystemRandom()
        let changes = ChangeBroadcaster()
        let secrets = InMemorySecretStore()
        let store = try DataStore(url: nil, clock: clock)
        let yt = YouTubeStack(http: sharedHTTP, settings: store.settings, secrets: secrets, cache: store.responseCache,
                              clock: clock, random: random, changes: changes)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ytp-e2e-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = AudioCacheStore(directory: dir, settings: store.settings, clock: clock)
        let data = DataServices(store: store, youtube: yt.api, youtubeAuth: yt.auth, audioCache: cache, http: sharedHTTP,
                                secrets: secrets, clock: clock, random: random, changes: changes, notifier: PrintNotifier())

        // 1. search
        let songs = try await data.music.searchSongs("Daft Punk Get Lucky", limit: 10)
        print("[e2e] search: \(songs.count) songs, first: \(songs.first.map { "\($0.videoId) \($0.title) / \($0.artist)" } ?? "-")")
        let first = try #require(songs.first)
        #expect(MediaID.isYouTubeId(first.videoId))

        // 2. play now
        let q = await data.queue.add([first], at: .now)
        #expect(q.items.first?.track.videoId == first.videoId)
        print("[e2e] queue after play-now: \(q.items.count) item(s), index \(q.index)")

        // 3. resolve through the source walk
        let resolver = PlaybackSourceResolver(planner: data.planner, libraries: data.librarySources, folder: NoFolder(),
                                              cache: cache, youtube: yt.streams, deferred: data.deferred, missing: data.missing)
        let source = try await resolver.resolve(first, budgetKbps: nil)
        guard case .youtube(let audio) = source else { Issue.record("expected a YouTube source, got \(source)"); return }
        print("[e2e] resolved: itag \(audio.itag) \(audio.mime) \(audio.kbps ?? -1) kbps, length \(audio.contentLength ?? -1)")
        #expect(audio.mime.contains("audio/mp4"))

        // 4. ranged GET, expect an ftyp box
        var headers = audio.headers
        headers["Range"] = "bytes=0-2047"
        let resp = try await sharedHTTP.send(HTTPRequest(method: .get, url: audio.url, headers: headers))
        print("[e2e] ranged GET: status \(resp.status), \(resp.body.count) bytes")
        #expect(resp.status == 206 || resp.status == 200)
        #expect(resp.body.count >= 8)
        #expect(String(data: resp.body.subdata(in: 4..<8), encoding: .ascii) == "ftyp")

        // 5. radio, and 6. the queue top-up
        let radio = try await data.music.radio(videoId: first.videoId)
        print("[e2e] radio: \(radio.count) tracks")
        #expect(radio.count > 1)
        var items = 0
        for _ in 0..<40 {
            items = await data.queue.current().items.count
            if items > 1 { break }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        print("[e2e] queue after autofill: \(items) items")
        #expect(items > 1)
    }
}
