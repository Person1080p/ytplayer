import Foundation
import Testing
import YTPCore
@testable import YTPPlayback

struct FakePlanner: SourcePlanning {
    var order: [SourceId]
    func plan(for videoId: String) async -> [SourceId] {
        if let own = MediaID.ownLibrary(videoId) {
            return [own.sourceId] + order.filter { $0 != own.sourceId && $0 != .youtube }
        }
        return order
    }
    func notFoundMessage(tried: [SourceId]) -> String {
        if tried.isEmpty { return PlaybackSourceResolver.noSourceMessage }
        let labels = tried.map(\.notFoundLabel)
        if labels.count == 1 { return "Not found in \(labels[0])" }
        return "Not found in \(labels.dropLast().joined(separator: ", ")) or \(labels.last!)"
    }
}

final class FakeLibrary: LibrarySource, @unchecked Sendable {
    let id: LibrarySourceId
    var item: LibraryItem?
    var fails = false
    var calls = 0
    init(_ id: LibrarySourceId, item: LibraryItem? = nil, fails: Bool = false) { self.id = id; self.item = item; self.fails = fails }
    func isReady() async -> Bool { true }
    func search(_ query: String, limit: Int) async throws -> [Track] { [] }
    func choice(for track: Track) async throws -> LibraryChoice { LibraryChoice() }
    func setMatch(videoId: String, itemId: String) async throws -> Track { throw YTPError.notFound("x") }
    func clearMatch(videoId: String, mode: LibraryChoice.Mode) async throws {}
    func findItem(for track: Track) async throws -> LibraryItem? {
        calls += 1
        if fails { throw YTPError.network("down") }
        return item
    }
    func stream(for item: LibraryItem, budgetKbps: Int?) async throws -> LibraryStream {
        LibraryStream(url: URL(string: "https://plex.example/\(item.itemId)")!, kbps: 320)
    }
}

struct FakeFolder: FolderAccess {
    var root: URL?
    func state() async -> FolderState { FolderState(state: root == nil ? .none : .ready) }
    func rootURL() async -> URL? { root }
    func pick(folder url: URL) async throws {}
    func rescan() async {}
    func remove() async {}
}

final class FakeYouTube: YouTubeStreamResolver, @unchecked Sendable {
    var error: YTPError?
    var resolved: [String] = []
    var invalidated: [String] = []
    func resolve(videoId: String, level: AudioLevel, options: ResolveOptions) async throws -> ResolvedAudio {
        resolved.append(videoId)
        if let error { throw error }
        return ResolvedAudio(videoId: videoId, url: URL(string: "https://rr1.googlevideo.com/videoplayback?id=\(videoId)")!,
                             itag: 140, mime: "audio/mp4", kbps: 130, contentLength: 1000, expiresAt: Date().addingTimeInterval(3600),
                             client: .androidVR)
    }
    func invalidate(videoId: String) async { invalidated.append(videoId) }
}

struct FakeDeferred: DeferredResolving {
    var map: [String: String?] = [:]
    func youtubeVideoID(for videoId: String) async throws -> String? {
        if MediaID.isLibraryOnlyId(videoId) { return nil }
        if let v = map[videoId] { return v }
        return MediaID.isDeferredId(videoId) ? nil : videoId
    }
    func resolve(artist: String, title: String, duration: Int?, force: Bool) async throws -> Track? { nil }
}

final class FakeMissing: MissingAudioStore, @unchecked Sendable {
    var marked: [String: String] = [:]
    func all() -> Set<String> { Set(marked.keys) }
    func mark(_ videoId: String, reason: String) { marked[videoId] = reason }
    func clear(_ videoId: String) { marked[videoId] = nil }
}

@Suite struct SourceResolverTests {
    let track = Track(videoId: "dQw4w9WgXcQ", title: "Song", artist: "Band", duration: 200)
    let plexItem = LibraryItem(source: .plex, itemId: "42", title: "Song", artist: "Band")

    func make(order: [SourceId], plex: FakeLibrary = FakeLibrary(.plex), jf: FakeLibrary = FakeLibrary(.jellyfin),
              local: FakeLibrary = FakeLibrary(.local), root: URL? = nil, yt: FakeYouTube = FakeYouTube(),
              deferred: FakeDeferred = FakeDeferred(), missing: FakeMissing = FakeMissing(), hours: Int = 3,
              cacheDir: URL = tempDir()) -> PlaybackSourceResolver {
        let cache = AudioCacheStore(directory: cacheDir, settings: MemoryKV([SettingsKey.audioCacheHours: String(hours)]))
        return PlaybackSourceResolver(planner: FakePlanner(order: order), libraries: [plex, jf, local], folder: FakeFolder(root: root),
                                      cache: cache, youtube: yt, deferred: deferred, missing: missing)
    }

    @Test func libraryFirstThenYouTube() async throws {
        let yt = FakeYouTube()
        let missing = FakeMissing()
        missing.marked[track.videoId] = "old"
        let r = make(order: [.plex, .youtube], plex: FakeLibrary(.plex, item: plexItem), yt: yt, missing: missing)
        let s = try await r.resolve(track, budgetKbps: nil)
        #expect(s.audioSource == .plex)
        #expect(yt.resolved.isEmpty)
        #expect(missing.marked.isEmpty, "a success clears missing")
        let r2 = make(order: [.plex, .youtube], yt: yt)
        let s2 = try await r2.resolve(track, budgetKbps: nil)
        #expect(s2.audioSource == .youtube)
        #expect(yt.resolved == [track.videoId])
    }

    @Test func ownLibraryFirstAndNeverYouTube() async throws {
        let plex = FakeLibrary(.plex, item: plexItem)
        let yt = FakeYouTube()
        let r = make(order: [.youtube, .jellyfin], plex: plex, yt: yt)
        let s = try await r.resolve(Track(videoId: "plex_42", title: "Song", artist: "Band"), budgetKbps: nil)
        #expect(s.audioSource == .plex)
        let none = make(order: [.youtube], yt: yt)
        await #expect(throws: YTPError.self) { try await none.resolve(Track(videoId: "plex_43", title: "x", artist: "y"), budgetKbps: nil) }
        #expect(yt.resolved.isEmpty)
    }

    @Test func cacheHitAtTheYouTubePosition() async throws {
        let dir = tempDir()
        try Data([1, 2, 3]).write(to: dir.appendingPathComponent("Band - Song [\(track.videoId)].m4a"))
        let yt = FakeYouTube()
        let plex = FakeLibrary(.plex, item: plexItem)
        let first = make(order: [.plex, .youtube], plex: plex, yt: yt, cacheDir: dir)
        #expect(try await first.resolve(track, budgetKbps: nil).audioSource == .plex, "the cache only counts at YouTube's place")
        let r = make(order: [.youtube, .plex], yt: yt, cacheDir: dir)
        #expect(try await r.resolve(track, budgetKbps: nil).audioSource == .cache)
        #expect(try await r.resolve(track, budgetKbps: 48).audioSource == .youtube, "cache_ok fails at a low budget")
        #expect(try await r.resolve(track, budgetKbps: nil, walk: SourceWalkOptions(skipCache: true)).audioSource == .youtube)
        let off = make(order: [.youtube], yt: yt, hours: 0, cacheDir: dir)
        #expect(try await off.resolve(track, budgetKbps: nil).audioSource == .youtube)
    }

    @Test func notFoundMarksMissingWithTheCopy() async throws {
        let missing = FakeMissing()
        let r = make(order: [.plex, .jellyfin, .youtube], deferred: FakeDeferred(map: [track.videoId: Optional<String>.none]), missing: missing)
        do {
            _ = try await r.resolve(track, budgetKbps: nil)
            Issue.record("expected an error")
        } catch let e as YTPError {
            #expect(e.message == "Not found in Plex, Jellyfin or YouTube. Pick a copy with ⋯ → Change audio source.")
        }
        #expect(missing.marked[track.videoId] == "Not found in Plex, Jellyfin or YouTube")
    }

    @Test func noSourceOnDoesNotMarkMissing() async throws {
        let missing = FakeMissing()
        let r = make(order: [], missing: missing)
        do {
            _ = try await r.resolve(track, budgetKbps: nil)
            Issue.record("expected an error")
        } catch let e as YTPError {
            #expect(e == .notConfigured(PlaybackSourceResolver.noSourceMessage))
        }
        #expect(missing.marked.isEmpty)
    }

    @Test func libraryFailureIsReportedUnlessAnotherSourcePlays() async throws {
        let failing = FakeLibrary(.plex, fails: true)
        let yt = FakeYouTube()
        let r = make(order: [.plex, .youtube], plex: failing, yt: yt)
        #expect(try await r.resolve(track, budgetKbps: nil).audioSource == .youtube)
        let only = make(order: [.plex], plex: failing)
        do {
            _ = try await only.resolve(track, budgetKbps: nil)
            Issue.record("expected an error")
        } catch let e as YTPError {
            #expect(e.message == "Plex can't play this song right now")
        }
        do {
            _ = try await only.resolve(Track(videoId: "plex_9", title: "x", artist: "y"), budgetKbps: nil)
        } catch let e as YTPError {
            #expect(e.message == "This song is only in Plex, which can't play it right now")
        }
    }

    @Test func videoGoneMarksMissingAndRateLimitDoesNot() async throws {
        let yt = FakeYouTube()
        yt.error = .videoGone("This video isn't available on YouTube any more. Pick another with ⋯ → Change audio source.")
        let missing = FakeMissing()
        let r = make(order: [.youtube], yt: yt, missing: missing)
        await #expect(throws: YTPError.self) { try await r.resolve(track, budgetKbps: nil) }
        #expect(missing.marked[track.videoId] != nil)
        let yt2 = FakeYouTube()
        yt2.error = .rateLimited("YouTube is limiting requests from this device")
        let m2 = FakeMissing()
        let r2 = make(order: [.youtube], yt: yt2, missing: m2)
        await #expect(throws: YTPError.rateLimited("YouTube is limiting requests from this device")) { try await r2.resolve(track, budgetKbps: nil) }
        #expect(m2.marked.isEmpty)
    }

    @Test func musicFolderFileAndSkipLocal() async throws {
        let root = tempDir()
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Band"), withIntermediateDirectories: true)
        try Data([1]).write(to: root.appendingPathComponent("Band/Song.mp3"))
        let item = LibraryItem(source: .local, itemId: "0123456789abcdef", title: "Song", artist: "Band", relativePath: "Band/Song.mp3")
        let yt = FakeYouTube()
        let r = make(order: [.local, .youtube], local: FakeLibrary(.local, item: item), root: root, yt: yt)
        let s = try await r.resolve(track, budgetKbps: nil)
        guard case .localFile(let url, _) = s else { Issue.record("expected a local file"); return }
        #expect(url.lastPathComponent == "Song.mp3")
        #expect(s.isLocal)
        let skipped = try await r.resolve(track, budgetKbps: nil, walk: SourceWalkOptions(skipLocal: true))
        #expect(skipped.audioSource == .youtube)
        let noRoot = make(order: [.local, .youtube], local: FakeLibrary(.local, item: item), root: nil, yt: yt)
        #expect(try await noRoot.resolve(track, budgetKbps: nil).audioSource == .youtube)
    }

    @Test func deferredIdsPlayTheirMatchedVideo() async throws {
        let yt = FakeYouTube()
        let r = make(order: [.youtube], yt: yt, deferred: FakeDeferred(map: ["song_0123456789abcdef": "abcdefghijk"]))
        let s = try await r.resolve(Track(videoId: "song_0123456789abcdef", title: "x", artist: "y"), budgetKbps: nil)
        guard case .youtube(let a) = s else { Issue.record("expected YouTube"); return }
        #expect(a.videoId == "abcdefghijk")
        _ = try await r.reresolveYouTube(videoId: "abcdefghijk", level: .high, startAfter: .androidVR)
        #expect(yt.invalidated == ["abcdefghijk"])
    }

    @Test func slowRemoteFallsBackFastWhenLocalCopyIsReadyAndCoolsDown() async throws {
        final class SlowLibrary: LibrarySource, @unchecked Sendable {
            let id: LibrarySourceId = .plex
            private let lock = NSLock()
            private var _calls = 0
            var calls: Int { lock.withLock { _calls } }
            func isReady() async -> Bool { true }
            func search(_ query: String, limit: Int) async throws -> [Track] { [] }
            func choice(for track: Track) async throws -> LibraryChoice { LibraryChoice() }
            func setMatch(videoId: String, itemId: String) async throws -> Track { throw YTPError.notFound("x") }
            func clearMatch(videoId: String, mode: LibraryChoice.Mode) async throws {}
            func findItem(for track: Track) async throws -> LibraryItem? {
                lock.withLock { _calls += 1 }
                try await Task.sleep(nanoseconds: 5_000_000_000)
                return nil
            }
            func stream(for item: LibraryItem, budgetKbps: Int?) async throws -> LibraryStream {
                LibraryStream(url: URL(string: "https://plex.example/1")!, kbps: 320)
            }
        }
        let dir = tempDir()
        try Data([1, 2, 3]).write(to: dir.appendingPathComponent("Band - Song [\(track.videoId)].m4a"))
        let slow = SlowLibrary()
        let clock = ManualClock()
        let cache = AudioCacheStore(directory: dir, settings: MemoryKV([SettingsKey.audioCacheHours: "3"]), clock: clock)
        let r = PlaybackSourceResolver(planner: FakePlanner(order: [.plex, .youtube]),
                                       libraries: [slow, FakeLibrary(.jellyfin), FakeLibrary(.local)],
                                       folder: FakeFolder(root: nil), cache: cache, youtube: FakeYouTube(),
                                       deferred: FakeDeferred(), missing: FakeMissing(),
                                       libraryLegTimeout: 5, localFallbackTimeout: 0.15, remoteCooldown: 60, clock: clock)
        let t0 = Date()
        let first = try await r.resolve(track, budgetKbps: nil)
        let firstElapsed = Date().timeIntervalSince(t0)
        #expect(first.audioSource == .cache)
        #expect(firstElapsed < 1.5, "should use the shorter localFallbackTimeout, not libraryLegTimeout")
        #expect(slow.calls == 1)

        // Second song during cooldown skips Plex immediately (0 ms, no call).
        let t1 = Date()
        let second = try await r.resolve(track, budgetKbps: nil)
        #expect(second.audioSource == .cache)
        #expect(Date().timeIntervalSince(t1) < 0.2)
        #expect(slow.calls == 1, "Plex should stay in unreachable cooldown")

        // Clearing unreachable (e.g. network change) retries Plex again.
        r.clearUnreachable()
        _ = try await r.resolve(track, budgetKbps: nil)
        #expect(slow.calls == 2)

        // Second consecutive timeout after cooldown expires escalates to 5x (300 s), still skipped at +90 s.
        clock.advance(61)
        _ = try await r.resolve(track, budgetKbps: nil)
        #expect(slow.calls == 3)
        clock.advance(90)
        _ = try await r.resolve(track, budgetKbps: nil)
        #expect(slow.calls == 3, "escalated cooldown should still skip Plex at +90 s")
    }
}
