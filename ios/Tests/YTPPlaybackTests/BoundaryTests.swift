import Foundation
import Testing
import YTPCore
@testable import YTPPlayback

/// Track boundaries in the background (device reports 2026-12: YouTube → Plex after a song radio, Plex → music folder,
/// phone locked, playback stopped at the end of the song). The next song must be fully prepared well before the end,
/// the app must hold background time from before the end until the next song plays, and a copy that fails at the
/// boundary must fall back to the next source for that song without stopping.
@Suite struct BoundaryTests {
    func preloads(_ a: [PlayerAction]) -> [String] {
        a.compactMap { if case .preload(_, let uid, _) = $0 { return uid } else { return nil } }
    }

    /// The current item resolved to `source`, ready and audibly playing at `at`.
    func play(_ h: inout Harness, _ source: AudioSource, at: Double = 5, buffered: [ClosedRange<Double>] = []) {
        let local = source == .local || source == .cache
        h.event(.sourceResolved(generation: h.gen, source: source, kbps: nil, isLive: false, isLocal: local))
        h.event(.readyToPlay(generation: h.gen, duration: 200))
        h.event(.playing(generation: h.gen))
        h.event(.time(generation: h.gen, position: at, buffered: buffered))
        h.advance(0.5)
        h.event(.time(generation: h.gen, position: at + 0.5, buffered: buffered))
    }

    /// Plays to `pos` (time observations), returning the actions of the last one.
    @discardableResult
    func reach(_ h: inout Harness, _ pos: Double, buffered: [ClosedRange<Double>] = []) -> [PlayerAction] {
        h.advance(0.5)
        return h.event(.time(generation: h.gen, position: pos, buffered: buffered))
    }

    /// Gapless advance into the prepared next item (uid `next`), resolved to `source`, before the queue hop arrives.
    func advance(_ h: inout Harness, into next: String, source: AudioSource) -> [PlayerAction] {
        reach(&h, 199.9, buffered: [0...200])
        var a = h.event(.ended(generation: h.gen, advancedTo: next))
        // The engine adopts the pre-inserted item and reports its source.
        a += h.event(.sourceResolved(generation: h.gen, source: source, kbps: nil, isLive: false, isLocal: source == .local))
        return a
    }

    // MARK: preparing the next song

    @Test func theNextSongIsPreparedAMinuteBeforeTheEnd() {
        var h = Harness()
        h.setQueue(3, play: true)
        play(&h, .youtube, buffered: [0...30])
        // Mid-song with the stream still downloading: nothing prepared yet.
        #expect(preloads(reach(&h, 100, buffered: [0...130])).isEmpty)
        // Inside the window: prepared now, with ≥ a minute left (time for a slow lookup, a failure and a fallback).
        let a = reach(&h, 141, buffered: [0...170])
        #expect(preloads(a) == ["u1"])
        #expect(200 - 141 >= PlayerStateMachine.preloadWindow - 1)
        #expect(PlayerStateMachine.preloadWindow >= 60)
        // Only once.
        #expect(preloads(reach(&h, 150, buffered: [0...180])).isEmpty)
    }

    @Test func aRadioThatReplacesUpNextPreparesTheNewNextSongAtOnce() {
        var h = Harness()
        h.startPlaying(3)
        play(&h, .youtube, at: 40, buffered: [0...70])
        #expect(h.m.preloaded == nil)
        // Song radio on the playing song: same current item, a new up next, 160 s before the end.
        var q = Harness.queue(3, version: 40)
        q.items = [q.items[0]] + (0..<20).map {
            QueueItem(uid: "r\($0)", track: Track(videoId: "radio\($0)xxxx", title: "R\($0)", artist: "B", duration: 180))
        }
        let a = h.m.queueChanged(q, now: h.now)
        #expect(loads(a).isEmpty && !a.contains(.pause))
        #expect(preloads(a) == ["r0"], "the new next song is prepared immediately, not in the last seconds")
        // A later queue change that keeps the same next song doesn't prepare it again.
        q.version = 41
        q.items.append(QueueItem(uid: "r99", track: Track(videoId: "radio99xxxxx", title: "R99", artist: "B")))
        #expect(preloads(h.m.queueChanged(q, now: h.now)).isEmpty)
    }

    @Test func aPlexNextItemIsInTheQueuePlayerBeforeTheBoundaryAndAdvancesNatively() {
        var h = Harness()
        h.setQueue(3, play: true)
        play(&h, .youtube, buffered: [0...30])
        let pre = reach(&h, 141, buffered: [0...170])
        #expect(preloads(pre) == ["u1"])
        // (The engine resolves u1 to Plex and pre-inserts the item; the machine keeps it as the prepared next item.)
        #expect(h.m.preloaded?.uid == "u1")
        let a = advance(&h, into: "u1", source: .plex)
        // Native gapless advance: adopted, no load, no pause, still playing.
        #expect(a.contains(.adoptPreloaded(uid: "u1", generation: h.gen)))
        #expect(loads(a).isEmpty && !a.contains(.pause) && !a.contains(.stopAudio))
        #expect(h.m.snapshot.playing && h.m.snapshot.source == .plex)
        #expect(loads(h.m.queueChanged(Harness.queue(3, index: 1, version: 10), now: h.now)).isEmpty)
    }

    // MARK: background time

    @Test func backgroundTimeIsHeldFromBeforeTheEndUntilTheNextSongPlays() {
        var h = Harness()
        h.setQueue(3, play: true)
        // Loading: held.
        #expect(h.m.needsBackgroundTime)
        play(&h, .youtube, buffered: [0...30])
        // Audio flowing mid-song: not needed (iOS keeps a playing app running).
        #expect(!h.m.needsBackgroundTime)
        reach(&h, 141, buffered: [0...170])
        #expect(!h.m.needsBackgroundTime)
        // Begun while the current song still plays, before its end notification.
        reach(&h, 200 - PlayerStateMachine.boundaryLead + 0.5, buffered: [0...200])
        #expect(h.m.needsBackgroundTime)
        #expect(h.m.snapshot.phase == .playing)
        _ = advance(&h, into: "u1", source: .plex)
        // The player moved on, but nothing is audible yet (and the queue hop is on its way): still held.
        #expect(h.m.needsBackgroundTime)
        _ = h.m.queueChanged(Harness.queue(3, index: 1, version: 10), now: h.now)
        #expect(h.m.needsBackgroundTime, "the advanced-to item hasn't played yet")
        h.event(.time(generation: h.gen, position: 0, buffered: [0...20]))
        h.advance(0.3)
        h.event(.time(generation: h.gen, position: 0.3, buffered: [0...20]))
        #expect(!h.m.needsBackgroundTime, "released once the next song is audibly playing")
        // A user pause never holds it.
        _ = h.m.userPause()
        #expect(!h.m.needsBackgroundTime)
    }

    // MARK: fallbacks at the boundary

    @Test func aPlexItemThatFailsRightAfterTheAdvanceFallsBackWithoutStopping() {
        var h = Harness()
        h.setQueue(3, play: true)
        play(&h, .youtube, buffered: [0...30])
        reach(&h, 141, buffered: [0...170])
        _ = advance(&h, into: "u1", source: .plex)
        // The Plex item fails before the queue hop has even arrived (this failure used to be dropped: the player sat
        // "playing" in silence with no background time until iOS suspended the app).
        let f = h.event(.failed(generation: h.gen, message: "The operation couldn't be completed (CoreMediaErrorDomain -12939)"))
        let l = loads(f)
        #expect(l.count == 1 && l[0].uid == "u1" && l[0].autoplay && l[0].skipSources == [.plex] && l[0].startAt == 0)
        #expect(!f.contains(.pause) && !f.contains(.stopAudio))
        #expect(toasts(f).isEmpty, "a fallback isn't a skip")
        #expect(h.m.snapshot.playing && h.m.needsBackgroundTime)
        // The queue hop arrives: no second load.
        #expect(loads(h.m.queueChanged(Harness.queue(3, index: 1, version: 10), now: h.now)).isEmpty)
        // The next source (folder / YouTube) plays it.
        play(&h, .youtube, at: 1)
        #expect(h.m.snapshot.phase == .playing && h.m.snapshot.source == .youtube && h.m.snapshot.playing)
        #expect(!h.m.needsBackgroundTime)
    }

    @Test func aPlexItemThatNeverStartsAfterTheAdvanceFallsBackWithinTheBackgroundBudget() {
        var h = Harness()
        h.setQueue(3, play: true)
        play(&h, .youtube, buffered: [0...30])
        reach(&h, 141, buffered: [0...170])
        _ = advance(&h, into: "u1", source: .plex)
        _ = h.m.queueChanged(Harness.queue(3, index: 1, version: 10), now: h.now)
        // The pre-inserted Plex item just waits (no data, no error): position stuck at 0.
        h.advance(PlayerStateMachine.libraryStartTimeout - 1)
        #expect(loads(h.m.tick(now: h.now, position: 0)).isEmpty)
        h.advance(1.5)
        let a = h.m.tick(now: h.now, position: 0)
        let l = loads(a)
        #expect(l.count == 1 && l[0].uid == "u1" && l[0].skipSources == [.plex] && l[0].autoplay)
        #expect(PlayerStateMachine.libraryStartTimeout + 15 < 30, "fallback + a fresh load fit in ~30 s of background time")
        #expect(!a.contains(.pause))
    }

    @Test func aFailedPreparedItemIsPreparedAgainFromTheNextSourceAtOnce() {
        var h = Harness()
        h.setQueue(3, play: true)
        play(&h, .youtube, buffered: [0...30])
        #expect(preloads(reach(&h, 141, buffered: [0...170])) == ["u1"])
        // The pre-inserted Plex item failed while it waited.
        let a = h.event(.preloadFailed(uid: "u1", source: .plex, message: "HTTP 401"))
        #expect(preloads(a) == ["u1"], "prepared again right away")
        #expect(h.m.skippedSources(for: "vid1xxxxx") == [.plex])
        // A YouTube item that fails as the next item teaches nothing new: tried again after the pause.
        let b = h.event(.preloadFailed(uid: "u1", source: .youtube, message: "403"))
        #expect(preloads(b).isEmpty)
        h.advance(PlayerStateMachine.preloadRetryAfter + 0.5)
        #expect(preloads(reach(&h, 160, buffered: [0...190])) == ["u1"])
        // A cold load of that song later still skips Plex; changing its source by hand forgets the skip.
        _ = h.m.reloadSource(videoId: "vid1xxxxx", now: h.now)
        #expect(h.m.skippedSources(for: "vid1xxxxx").isEmpty)
    }

    // MARK: Plex ↔ music folder

    @Test func plexToFolderPreparesTheFolderSongEarlyAndFallsBackIfItCantBeRead() {
        var h = Harness()
        h.setQueue(3, play: true)
        play(&h, .plex, buffered: [0...40])
        #expect(preloads(reach(&h, 120, buffered: [0...150])).isEmpty)
        #expect(preloads(reach(&h, 141, buffered: [0...170])) == ["u1"])
        #expect(h.m.needsBackgroundTime == false)
        let a = advance(&h, into: "u1", source: .local)
        #expect(a.contains(.adoptPreloaded(uid: "u1", generation: h.gen)) && loads(a).isEmpty)
        // The folder file can't be read while the phone is locked: the next source plays the song at once.
        let f = h.event(.failed(generation: h.gen, message: "NSCocoaErrorDomain 257"))
        let l = loads(f)
        #expect(l.count == 1 && l[0].uid == "u1" && l[0].skipLocal && l[0].autoplay && l[0].startAt == 0)
        #expect(!f.contains(.pause) && h.m.snapshot.playing)
        play(&h, .youtube, at: 1)
        #expect(h.m.snapshot.phase == .playing && h.m.snapshot.source == .youtube)
    }

    @Test func folderToPlexPreparesThePlexSongAsSoonAsTheFolderSongIsReady() {
        var h = Harness()
        h.setQueue(3, play: true)
        h.event(.sourceResolved(generation: h.gen, source: .local, kbps: nil, isLive: false, isLocal: true))
        // A local file is fully there: the next song (Plex) is prepared minutes before the boundary.
        #expect(preloads(h.event(.readyToPlay(generation: h.gen, duration: 200))) == ["u1"])
        h.event(.playing(generation: h.gen))
        reach(&h, 1)
        reach(&h, 1.5)
        let a = advance(&h, into: "u1", source: .plex)
        #expect(a.contains(.adoptPreloaded(uid: "u1", generation: h.gen)) && loads(a).isEmpty)
        h.event(.playing(generation: h.gen))
        h.event(.time(generation: h.gen, position: 0.1, buffered: [0...30]))
        h.advance(0.3)
        h.event(.time(generation: h.gen, position: 0.4, buffered: [0...30]))
        #expect(h.m.snapshot.phase == .playing && h.m.snapshot.source == .plex && h.m.audioConfirmed)
        // Plex plays on: no fallback ever fires.
        h.advance(PlayerStateMachine.libraryStartTimeout + 1)
        #expect(loads(h.m.tick(now: h.now, position: 13)).isEmpty)
    }

    @Test func aColdLoadAtTheBoundaryAlsoFallsBackFromASilentLibraryItem() {
        var h = Harness()
        h.setQueue(3, play: true)
        play(&h, .youtube, buffered: [0...30])
        // No prepared item (it failed twice): a cold load after the end, resolved to Jellyfin, never starts.
        h.m.preloadFailed(uid: "u1", now: h.now)
        reach(&h, 199.9, buffered: [0...200])
        #expect(setIndexes(h.event(.ended(generation: h.gen, advancedTo: nil))) == [1])
        #expect(h.m.needsBackgroundTime, "held through the queue hop")
        let l = loads(h.m.queueChanged(Harness.queue(3, index: 1, version: 10), now: h.now))
        #expect(l.count == 1 && l[0].uid == "u1" && l[0].autoplay)
        h.event(.sourceResolved(generation: h.gen, source: .jellyfin, kbps: 320, isLive: false, isLocal: false))
        h.advance(PlayerStateMachine.libraryStartTimeout + 0.5)
        let r = loads(h.m.tick(now: h.now, position: nil))
        #expect(r.count == 1 && r[0].skipSources == [.jellyfin])
    }
}

@Suite struct BoundaryResolverTests {
    let track = Track(videoId: "dQw4w9WgXcQ", title: "Song", artist: "Band", duration: 200)

    func make(order: [SourceId], plex: FakeLibrary = FakeLibrary(.plex), local: FakeLibrary = FakeLibrary(.local), root: URL? = nil,
              missing: FakeMissing = FakeMissing()) -> PlaybackSourceResolver {
        let cache = AudioCacheStore(directory: tempDir(), settings: MemoryKV([SettingsKey.audioCacheHours: "3"]))
        return PlaybackSourceResolver(planner: FakePlanner(order: order), libraries: [plex, FakeLibrary(.jellyfin), local],
                                      folder: FakeFolder(root: root), cache: cache, youtube: FakeYouTube(), deferred: FakeDeferred(),
                                      missing: missing)
    }

    @Test func aSkippedSourceIsPassedOverToTheNextOne() async throws {
        let plex = FakeLibrary(.plex, item: LibraryItem(source: .plex, itemId: "42", title: "Song", artist: "Band"))
        let r = make(order: [.plex, .youtube], plex: plex)
        #expect(try await r.resolve(track, budgetKbps: nil).audioSource == .plex)
        let s = try await r.resolve(track, budgetKbps: nil, walk: SourceWalkOptions(skipSources: [.plex]))
        #expect(s.audioSource == .youtube && plex.calls == 1)
    }

    @Test func aPlexOnlySongWithPlexSkippedIsUnavailableNotMissing() async throws {
        let missing = FakeMissing()
        let own = Track(videoId: "plex_42", title: "Song", artist: "Band")
        let r = make(order: [.plex, .youtube], plex: FakeLibrary(.plex, item: LibraryItem(source: .plex, itemId: "42", title: "Song", artist: "Band")),
                     missing: missing)
        do {
            _ = try await r.resolve(own, budgetKbps: nil, walk: SourceWalkOptions(skipSources: [.plex]))
            Issue.record("expected a failure")
        } catch {
            let e = YTPError.wrap(error)
            #expect(e.message.contains("can't play it right now"))
            if case .notFound = e { Issue.record("must not be not-found") }
        }
        #expect(missing.marked.isEmpty)
    }

    func folderSetup(_ name: String, contents: Data? = Data("ID3abcd".utf8)) -> (URL, FakeLibrary) {
        let root = tempDir()
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        if let contents { _ = FileManager.default.createFile(atPath: root.appendingPathComponent(name).path, contents: contents) }
        let item = LibraryItem(source: .local, itemId: "f1", title: "Song", artist: "Band", relativePath: name)
        return (root, FakeLibrary(.local, item: item))
    }

    @Test func aReadableFolderFilePlaysFromTheFolder() async throws {
        let (root, local) = folderSetup("song.mp3")
        let r = make(order: [.local, .youtube], local: local, root: root)
        let s = try await r.resolve(track, budgetKbps: nil)
        #expect(s.audioSource == .local)
        #expect(PlaybackSourceResolver.folderFileProblem(root.appendingPathComponent("song.mp3")) == nil)
    }

    @Test func anUnreadableFolderFileGoesToTheNextSourceAtOnce() async throws {
        let (root, local) = folderSetup("locked.flac")
        let file = root.appendingPathComponent("locked.flac")
        // Like a provider file under data protection while the phone is locked: it exists but can't be opened.
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path) }
        guard !FileManager.default.isReadableFile(atPath: file.path) else { return }   // running as root
        #expect(PlaybackSourceResolver.folderFileProblem(file)?.contains("can't be read") == true)
        let s = try await make(order: [.local, .youtube], local: local, root: root).resolve(track, budgetKbps: nil)
        #expect(s.audioSource == .youtube)
    }

    @Test func anICloudPlaceholderGoesToTheNextSource() async throws {
        let (root, local) = folderSetup("evicted.m4a", contents: nil)
        _ = FileManager.default.createFile(atPath: root.appendingPathComponent(".evicted.m4a.icloud").path, contents: Data("x".utf8))
        #expect(PlaybackSourceResolver.folderFileProblem(root.appendingPathComponent("evicted.m4a"))?.contains("iCloud") == true)
        let s = try await make(order: [.local, .youtube], local: local, root: root).resolve(track, budgetKbps: nil)
        #expect(s.audioSource == .youtube)
    }
}

@Suite struct FolderStagingTests {
    @Test func upcomingFolderSongsAreCopiedIntoTheAppsStorage() throws {
        let src = tempDir(), dir = tempDir()
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        var copies: [URL] = []
        for i in 0..<6 {
            let f = src.appendingPathComponent("s\(i).flac")
            _ = FileManager.default.createFile(atPath: f.path, contents: Data(repeating: UInt8(i), count: 3000 + i))
            let c = try FolderStaging.stage(f, in: dir, keep: 4)
            #expect(try Data(contentsOf: c) == Data(contentsOf: f))
            #expect(c.pathExtension == "flac")
            copies.append(c)
        }
        // Reused, not copied again.
        let again = try FolderStaging.stage(src.appendingPathComponent("s5.flac"), in: dir, keep: 4)
        #expect(again == copies[5])
        // Only the newest few are kept.
        let left = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(left.count <= 4 && left.contains(copies[5].lastPathComponent))
        #expect(FolderStaging.isInside(copies[0], container: dir) && !FolderStaging.isInside(src, container: dir))
    }

    @Test func anUnreadableFolderSongFailsToStageWithTheReason() throws {
        let src = tempDir(), dir = tempDir()
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        let f = src.appendingPathComponent("locked.mp3")
        _ = FileManager.default.createFile(atPath: f.path, contents: Data(repeating: 1, count: 100))
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: f.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: f.path) }
        guard !FileManager.default.isReadableFile(atPath: f.path) else { return }
        #expect(throws: YTPError.self) { _ = try FolderStaging.stage(f, in: dir) }
        #expect(throws: YTPError.self) { _ = try FolderStaging.stage(src.appendingPathComponent("gone.mp3"), in: dir) }
    }
}

@Suite struct PlaybackDiagnosticsTests {
    @Test func keepsTheLastEventsInOrder() {
        let d = PlaybackDiagnostics(capacity: 10)
        for i in 0..<25 { d.record("k", "event \(i)") }
        let e = d.events()
        #expect(e.count == 10 && e.first?.text == "event 15" && e.last?.text == "event 24")
        d.setAppState("bg")
        d.record("bgtask", "begin")
        #expect(d.events().last?.state == "bg")
    }

    @Test func exportsWithoutTokens() {
        let d = PlaybackDiagnostics(capacity: 50)
        d.addSecret("SeCrEtToKeN123")
        d.record("source", "plex direct http://192.168.0.243:32400/library/parts/9/file.flac?X-Plex-Token=SeCrEtToKeN123")
        d.record("error", "url https://j/Audio/1/stream.mp3?api_key=abc123&static=true failed; header X-Plex-Token: zzz999")
        d.record("note", "the token SeCrEtToKeN123 leaked in an error message")
        let text = d.exportText(header: "YTP test")
        #expect(!text.contains("SeCrEtToKeN123") && !text.contains("abc123") && !text.contains("zzz999"))
        #expect(text.contains("192.168.0.243:32400") && text.hasPrefix("YTP test"))
        #expect(d.displayLines().allSatisfy { !$0.contains("SeCrEtToKeN123") })
        #expect(PlaybackDiagnostics.describe(URL(string: "https://rr1.googlevideo.com/videoplayback?sig=x&n=y")!) == "https://rr1.googlevideo.com/videoplayback")
    }

    @Test func survivesARelaunchThroughItsFile() async throws {
        let file = tempDir().appendingPathComponent("diag.log")
        let a = PlaybackDiagnostics(capacity: 20)
        a.attach(file: file)
        a.record("ended", "u0 → gapless u1")
        a.flush()
        // The write runs on the utility queue.
        for _ in 0..<50 where !FileManager.default.fileExists(atPath: file.path) { try await Task.sleep(nanoseconds: 20_000_000) }
        try await Task.sleep(nanoseconds: 50_000_000)
        let b = PlaybackDiagnostics(capacity: 20)
        b.attach(file: file)
        #expect(b.events().contains { $0.kind == "ended" && $0.text == "u0 → gapless u1" })
    }
}

/// Device crash 2026-12 (build 1.0.57, iOS 27): `-[AVPlayerItem _attachToPlayer:]` aborted the app at background song
/// changes, the prepared next item being inserted again (queue player's own advance raced the engine's load; the
/// crossfade spare's item handed to the queue player). The backends follow `ItemAttachPlan`.
@Suite struct ItemAttachPlanTests {
    /// A tiny model of AVFoundation's rule: an item object may be attached to a player only once, ever.
    struct FakePlayers {
        var attached: Set<Int> = []
        var current: Int?
        var queue: [Int] = []
        var nextObject = 100
        /// Inserts per the plan; returns the object that went in (nil: nothing inserted). Traps like AVFoundation would.
        mutating func put(_ object: inout Int, everAttached: inout Bool) -> Int? {
            switch ItemAttachPlan.plan(isCurrent: current == object, isQueued: queue.contains(object), everAttached: everAttached) {
            case .keepCurrent, .keepQueued: return nil
            case .insert: break
            case .insertFresh:
                nextObject += 1
                object = nextObject
            }
            precondition(!attached.contains(object), "AVPlayerItem attached twice")
            attached.insert(object)
            everAttached = true
            queue.append(object)
            if current == nil { current = queue.first }
            return object
        }
    }

    @Test func neverInsertsAnItemTwice() {
        #expect(ItemAttachPlan.plan(isCurrent: true, isQueued: true, everAttached: true) == .keepCurrent)
        #expect(ItemAttachPlan.plan(isCurrent: false, isQueued: true, everAttached: true) == .keepQueued)
        #expect(ItemAttachPlan.plan(isCurrent: false, isQueued: false, everAttached: false) == .insert)
        #expect(ItemAttachPlan.plan(isCurrent: false, isQueued: false, everAttached: true) == .insertFresh)
    }

    @Test func boundaryRaceAdoptsTheAdvancedItem() {
        // Song 1 playing, song 2 prepared and queued after it.
        var p = FakePlayers()
        var song1 = 1, song2 = 2, a1 = false, a2 = false
        _ = p.put(&song1, everAttached: &a1)
        _ = p.put(&song2, everAttached: &a2)
        // The queue player advances by itself at the end of song 1.
        p.queue.removeFirst()
        p.current = song2
        // The engine's load for song 2 arrives (the end notification lost the race): nothing is inserted.
        #expect(p.put(&song2, everAttached: &a2) == nil)
        #expect(song2 == 2 && p.current == 2)
    }

    @Test func handoverAndReplayUseFreshItems() {
        // The crossfade spare held song 2 (attached there), then the queue player takes it: a fresh item.
        var p = FakePlayers()
        p.attached = [2]
        var song2 = 2, a2 = true
        let inserted = p.put(&song2, everAttached: &a2)
        #expect(inserted != nil && inserted != 2 && song2 == inserted)
        // It ends and is dropped by the queue player; play again → another fresh item.
        p.queue = []
        p.current = nil
        let again = p.put(&song2, everAttached: &a2)
        #expect(again != nil && again != inserted)
    }

    @Test func advanceDetection() {
        #expect(ItemAttachPlan.advancedInto(isCurrent: true, isQueued: false, failed: false))
        #expect(ItemAttachPlan.advancedInto(isCurrent: false, isQueued: true, failed: false))
        #expect(!ItemAttachPlan.advancedInto(isCurrent: false, isQueued: false, failed: false))
        #expect(!ItemAttachPlan.advancedInto(isCurrent: true, isQueued: true, failed: true))
    }
}

@Suite struct CrashVisibilityTests {
    typealias E = PlaybackDiagnostics.Event
    func e(_ kind: String, _ text: String, _ t: Double = 0) -> E { E(at: Date(timeIntervalSince1970: t), state: "bg", kind: kind, text: text) }

    @Test func unexpectedEndOnlyWhilePlaybackWanted() {
        let attached = e("app", "diagnostics attached")
        // Died at the boundary with the play intent on.
        let died = [attached, e("intent", "on · playing"), e("bgtask", "begin ok", 5)]
        #expect(PlaybackDiagnostics.uncleanEnd(died)?.kind == "bgtask")
        // Paused, then suspended and ended by iOS: not unexpected.
        #expect(PlaybackDiagnostics.uncleanEnd([attached, e("intent", "on · x"), e("intent", "off · x"), e("app", "entered background")]) == nil)
        // Terminated cleanly.
        #expect(PlaybackDiagnostics.uncleanEnd([attached, e("intent", "on · x"), e("app", "clean stop: app will terminate")]) == nil)
        // An older session played; the last one never did.
        #expect(PlaybackDiagnostics.uncleanEnd([attached, e("intent", "on · x"), attached, e("app", "player started")]) == nil)
        // A log from a build without intent events (the 1.0.57 export): load playing, no pause after it.
        let old = [attached, e("load", "LdRrrW55YIE uid 740a gen 1 at 0 s playing"), e("bgtask", "begin ok")]
        #expect(PlaybackDiagnostics.uncleanEnd(old)?.text == "begin ok")
        #expect(PlaybackDiagnostics.uncleanEnd(old + [e("pause", "app · playing")]) == nil)
        #expect(PlaybackDiagnostics.uncleanEnd([]) == nil)
    }

    @Test func importantEventsReachTheFileAtOnce() throws {
        let file = tempDir().appendingPathComponent("diag.log")
        let a = PlaybackDiagnostics(capacity: 20)
        a.attach(file: file)
        a.record("control", "gen 1 playing")
        a.record("bgtask", "begin ok")
        // No flush, no wait: the process could die right here.
        let b = PlaybackDiagnostics(capacity: 20)
        b.attach(file: file)
        let kinds = b.events().map(\.kind)
        #expect(kinds.contains("control") && kinds.contains("bgtask"))
        // The play intent wasn't recorded on, so the relaunch doesn't call it unexpected; with it on, it does.
        #expect(!b.events().contains { $0.text.hasPrefix("previous session ended unexpectedly") })
        b.record("intent", "on · playing")
        let c = PlaybackDiagnostics(capacity: 20)
        c.attach(file: file)
        #expect(c.events().contains { $0.text.hasPrefix("previous session ended unexpectedly") })
    }

    @Test func fileIsCompacted() throws {
        let file = tempDir().appendingPathComponent("diag.log")
        let a = PlaybackDiagnostics(capacity: 10)
        a.attach(file: file)
        for i in 0..<45 { a.record("ended", "event \(i)") }
        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n").count
        #expect(lines <= 20)
        let b = PlaybackDiagnostics(capacity: 10)
        b.attach(file: file)
        #expect(b.events().contains { $0.text == "event 44" })
    }

    @Test func callStackDigest() throws {
        let json = #"""
        {"callStackPerThread":true,"callStacks":[
          {"threadAttributed":false,"callStackRootFrames":[{"binaryName":"libsystem_kernel.dylib","offsetIntoBinaryTextSegment":10}]},
          {"threadAttributed":true,"callStackRootFrames":[{"binaryName":"libsystem_kernel.dylib","offsetIntoBinaryTextSegment":4242,
            "subFrames":[{"binaryName":"AVFCore","offsetIntoBinaryTextSegment":777,
              "subFrames":[{"binaryName":"YTP","offsetIntoBinaryTextSegment":1234}]}]}]}]}
        """#
        let frames = CrashDigest.topFrames(callStackTreeJSON: Data(json.utf8), limit: 5)
        #expect(frames == ["libsystem_kernel.dylib +4242", "AVFCore +777", "YTP +1234"])
        #expect(CrashDigest.topFrames(callStackTreeJSON: Data(json.utf8), limit: 2).count == 2)
        #expect(CrashDigest.topFrames(callStackTreeJSON: Data("nope".utf8)).isEmpty)
        #expect(CrashDigest.exceptionName(10) == "EXC_CRASH" && CrashDigest.signalName(6) == "SIGABRT")
        #expect(CrashDigest.exitLine([("memory limit", 2), ("watchdog", 0)]) == "memory limit 2")
        #expect(CrashDigest.exitLine([("watchdog", 0)]) == nil)
    }
}
