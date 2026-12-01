import Foundation
import Testing
import YTPCore
@testable import YTPData

@Suite struct StoreTests {
    @Test func schemaAndSettings() throws {
        let store = try DataStore(url: nil, clock: ManualClock())
        store.settings.set("prefs.scrobble", "1")
        store.settings.set("ytmusic.cookie_account", "me")
        store.settings.set("ytmusic.cookie_source", "webview")
        #expect(store.settings.bool("prefs.scrobble") == true)
        store.settings.deleteAll(withPrefix: "ytmusic.cookie")
        #expect(store.settings.string("ytmusic.cookie_account") == nil)
        #expect(store.settings.string("resolver.version") == "2")
        let tables = try store.db.query("SELECT name FROM sqlite_master WHERE type='table'").compactMap { $0[0].text }
        #expect(tables.contains("liked") && tables.contains("folder_files") && tables.contains("api_cache") && tables.contains("import_pending"))
    }

    @Test func trackUpsertKeepsKnownFields() throws {
        let store = try DataStore(url: nil, clock: ManualClock())
        store.tracks.upsert([Track(videoId: "dQw4w9WgXcQ", title: "T", artist: "A", album: "Al", duration: 200, thumbnail: "https://x")])
        store.tracks.upsert([Track(videoId: "dQw4w9WgXcQ", title: "T2", artist: "")])
        #expect(store.tracks.track("dQw4w9WgXcQ") == Track(videoId: "dQw4w9WgXcQ", title: "T2", artist: "A", album: "Al", duration: 200, thumbnail: "https://x"))
        store.tracks.upsert([])
    }

    @Test func settingsPrefixDeleteAndApiCache() throws {
        let store = try DataStore(url: nil, clock: ManualClock())
        store.settings.set("queue.state", "a"); store.settings.set("queue.state.fresh", "b"); store.settings.set("queue_x", "c")
        store.settings.deleteAll(withPrefix: "queue.state")
        #expect(store.settings.string("queue.state") == nil && store.settings.string("queue.state.fresh") == nil)
        #expect(store.settings.string("queue_x") == "c")   // `_` is not a wildcard
        store.responseCache.put("k", value: "v", expiresAt: 10)
        store.responseCache.put("k2", value: "v", expiresAt: 100)
        store.responseCache.purge(before: 50)
        #expect(store.responseCache.entry("k") == nil && store.responseCache.entry("k2")?.expiresAt == 100)
    }
}
