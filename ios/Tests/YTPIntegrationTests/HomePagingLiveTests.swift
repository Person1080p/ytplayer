import Foundation
import Testing
import YTPCore
import YTPData
import YTPPlayback
import YTPYouTube

/// Home paging against real YouTube (anonymous), exactly the calls HomeView makes: `home`, then `homeMore` with the returned token.
/// Opt-in: `YTP_LIVE=1 swift test --filter HomePagingLive`.
private let live = ProcessInfo.processInfo.environment["YTP_LIVE"] == "1"
private let sharedHTTP = URLSessionTransport()

private struct Quiet: UserNotifying { func toast(_ message: String) {} }

@Suite(.serialized, .enabled(if: live)) struct HomePagingLiveTests {
    @Test func homeThenThreeMorePages() async throws {
        let clock = SystemClock(), random = SystemRandom()
        let changes = ChangeBroadcaster()
        let secrets = InMemorySecretStore()
        let store = try DataStore(url: nil, clock: clock)
        let yt = YouTubeStack(http: sharedHTTP, settings: store.settings, secrets: secrets, cache: store.responseCache,
                              clock: clock, random: random, changes: changes)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ytp-home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = AudioCacheStore(directory: dir, settings: store.settings, clock: clock)
        let data = DataServices(store: store, youtube: yt.api, youtubeAuth: yt.auth, audioCache: cache, http: sharedHTTP,
                                secrets: secrets, clock: clock, random: random, changes: changes, notifier: Quiet())

        let first = try await data.music.home(refresh: false)
        print("[home] page 1: \(first.shelves.count) shelves \(first.shelves.map { $0.title }), token: \(first.continuation.map { "\($0.prefix(24))… (\($0.count) chars)" } ?? "nil")")
        #expect(!first.shelves.isEmpty)
        var seen = Set(first.shelves.map { $0.title })
        var token = try #require(first.continuation)
        for n in 2...4 {
            try await Task.sleep(nanoseconds: 3_000_000_000)   // paced like a user scrolling
            let page: HomeFeed
            do { page = try await data.music.homeMore(token: token) } catch {
                Issue.record("page \(n) threw: \(YTPError.wrap(error).message)"); return
            }
            let titles = page.shelves.map { $0.title }
            let fresh = titles.filter { !seen.contains($0) }
            print("[home] page \(n): \(page.shelves.count) shelves \(titles), \(fresh.count) new, token: \(page.continuation.map { "\($0.prefix(24))… (\($0.count) chars)" } ?? "nil")")
            #expect(!page.shelves.isEmpty, "page \(n) has no shelves")
            #expect(!fresh.isEmpty, "page \(n) repeats earlier shelves")
            #expect(page.continuation != token, "page \(n) returned the same token")
            seen.formUnion(titles)
            guard let next = page.continuation else { print("[home] feed ended after page \(n)"); break }
            token = next
        }
    }
}
