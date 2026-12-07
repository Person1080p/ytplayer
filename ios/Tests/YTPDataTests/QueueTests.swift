import Foundation
import Testing
import YTPCore
@testable import YTPData

@Suite struct QueueTests {
    func ids(_ q: Queue) -> [String] { q.items.map(\.track.videoId) }
    func uidGen() -> () -> String { var n = 0; return { n += 1; return "u\(n)" } }

    @Test func insertPositions() {
        var q = Queue()
        let uid = uidGen()
        q.add([T("a"), T("b")], at: .end, uid: uid)
        q.appendAuto([T("r1"), T("r2")], uid: uid)
        q.add([T("c")], at: .end, uid: uid)
        #expect(ids(q) == ["a", "b", "c", "r1", "r2"])
        q.add([T("n")], at: .next, uid: uid)
        #expect(ids(q) == ["a", "n", "b", "c", "r1", "r2"])
        q.add([T("now")], at: .now, uid: uid)
        #expect(q.current?.track.videoId == "now")
        #expect(q.items[q.index - 1].track.videoId == "a")
    }

    @Test func addToEmptyIgnoresPosition() {
        var q = Queue()
        q.add([T("a"), T("b")], at: .next, uid: uidGen())
        #expect(ids(q) == ["a", "b"] && q.index == 0)
        q.add([], at: .end, uid: uidGen())
        #expect(q.items.count == 2)
    }

    @Test func moveKeepsCurrent() {
        var q = Queue()
        q.add([T("a"), T("b"), T("c")], at: .end, uid: uidGen())
        q.index = 1
        q.moveItem(from: 2, to: 0)
        #expect(ids(q) == ["c", "a", "b"] && q.current?.track.videoId == "b")
        q.moveItem(from: 1, to: 1); q.moveItem(from: 9, to: 0)
        #expect(ids(q) == ["c", "a", "b"])
        q.moveItem(from: 2, to: 0)   // the playing item moves
        #expect(q.current?.track.videoId == "b" && q.index == 0)
    }

    @Test func removeCases() {
        var q = Queue()
        let uid = uidGen()
        q.add([T("a"), T("b"), T("c"), T("d")], at: .end, uid: uid)
        q.index = 2
        q.remove(uid: "u1")                        // before current
        #expect(q.index == 1 && q.current?.track.videoId == "c")
        q.remove(uid: "u3")                        // the current: index now points at what was next
        #expect(q.current?.track.videoId == "d")
        q.remove(uid: "u4")                        // last
        #expect(q.index == 0 && ids(q) == ["b"])
        q.remove(uid: "nope")
        #expect(ids(q) == ["b"])
        q.remove(uid: "u2")
        #expect(q.items.isEmpty && q.index == 0)
    }

    @Test func clearUpcomingAndAll() {
        var q = Queue()
        q.add([T("a"), T("b"), T("c")], at: .end, uid: uidGen())
        q.index = 1
        q.clearUpcoming()
        #expect(ids(q) == ["a", "b"])
        q.clearAll()
        #expect(q.items.isEmpty && q.index == 0)
    }

    @Test func shuffleOnlyPermutesUpcoming() {
        var q = Queue()
        q.add((0..<12).map { T("t\($0)") }, at: .end, uid: uidGen())
        q.index = 3
        let before = ids(q)
        q.shuffleUpcoming(using: SeededRandom(seed: 42))
        #expect(Array(ids(q)[0...3]) == Array(before[0...3]))
        #expect(Set(ids(q)) == Set(before))
        #expect(ids(q) != before)
    }

    @Test func appendAutoDedupes() {
        var q = Queue()
        q.add([T("a")], at: .end, uid: uidGen())
        q.appendAuto([T("a"), T("x"), T("x"), T("y")], uid: uidGen())
        #expect(ids(q) == ["a", "x", "y"] && q.items[1].auto)
    }

    @Test func autoplayOffDropsPendingAutos() {
        var q = Queue()
        let uid = uidGen()
        q.add([T("a"), T("b")], at: .end, uid: uid)
        q.appendAuto([T("r1"), T("r2")], uid: uid)
        q.add([T("n")], at: .end, uid: uid)   // before the autos
        q.setAutoplay(false)
        #expect(ids(q) == ["a", "b", "n"] && !q.autoplay)
        var q2 = Queue()
        q2.appendAuto([T("r")], uid: uid); q2.index = 0
        q2.setAutoplay(false)
        #expect(ids(q2) == ["r"])   // the current (auto) item stays
    }

    @Test func replaceClampsIndex() {
        var q = Queue()
        q.replace([T("a"), T("b")], index: 9, uid: uidGen())
        #expect(q.index == 1)
        q.replace([], index: 3, uid: uidGen())
        #expect(q.index == 0)
    }
}

@Suite struct QueueManagerTests {
    @Test func persistenceRoundTrip() async throws {
        let h = try Harness()
        let q = h.services.queue
        _ = await q.replace([T("dQw4w9WgXcQ"), T("aaaaaaaaaaa")], index: 1)
        _ = await q.setRepeat(.all)
        let saved = await q.current()
        #expect(saved.version == 2)
        // A new manager over the same settings restores the queue.
        let again = QueueManager(settings: h.kv, tracks: h.services.store.tracks, recommender: h.services.recommender,
                                 history: h.services.history, random: SeededRandom(seed: 1), changes: h.changes)
        let loaded = await again.current()
        #expect(loaded.items.map(\.track.videoId) == ["dQw4w9WgXcQ", "aaaaaaaaaaa"] && loaded.index == 1 && loaded.repeatMode == .all)
        #expect(h.services.store.tracks.track("aaaaaaaaaaa") != nil)
    }

    @Test func setIndexOutOfRange() async throws {
        let h = try Harness()
        _ = await h.services.queue.replace([T("a")], index: 0)
        await #expect(throws: YTPError.badRequest("index out of range")) { _ = try await h.services.queue.setIndex(5) }
    }

    @Test func publishesQueueChanges() async throws {
        let h = try Harness()
        var it = h.changes.changes().makeAsyncIterator()
        _ = await h.services.queue.add([T("a")], at: .end)
        if case .queue(let q)? = await it.next() { #expect(q.items.count == 1) } else { Issue.record("no queue change") }
    }

    @Test func radioIsTrackPlusThirty() async throws {
        let h = try Harness()
        let seed = T("seedseedsee", "Seed", "Band")
        h.youtube.radio["seedseedsee"] = (0..<45).map { T("radio\(String(format: "%06d", $0))", "Song \($0)", "Artist \($0)") }
        let q = try await h.services.queue.startRadio(from: seed)
        #expect(q.items.count == 31 && q.items[0].track.videoId == "seedseedsee" && q.autoplay)
        #expect(q.items.allSatisfy { !$0.auto })
    }

    @Test func radioOnTheCurrentSongKeepsItAndReplacesUpNext() async throws {
        let h = try Harness()
        let before = await h.services.queue.replace([T("aaaaaaaaaaa"), T("seedseedsee", "Seed", "Band"), T("ccccccccccc"), T("ddddddddddd")], index: 1)
        let current = before.items[1]
        // The fetched radio repeats the seed: it isn't queued twice.
        h.youtube.radio["seedseedsee"] = [T("seedseedsee", "Seed", "Band")] + (0..<30).map { T("radio\(String(format: "%06d", $0))", "Song \($0)", "Artist \($0)") }
        let q = try await h.services.queue.startRadio(from: T("seedseedsee", "Seed", "Band"))
        #expect(q.index == 1 && q.current?.uid == current.uid, "the playing item is untouched (same uid)")
        #expect(q.items[0].uid == before.items[0].uid, "what was played before stays")
        #expect(q.items.count == 2 + 30 && q.items.dropFirst(2).allSatisfy { $0.track.videoId.hasPrefix("radio") })
        #expect(q.items.filter { $0.track.videoId == "seedseedsee" }.count == 1)
        #expect(q.autoplay && q.version > before.version)
        // Persisted like any change.
        #expect(await h.services.queue.current() == q)
    }

    @Test func radioOnAnotherSongPlaysItFirst() async throws {
        let h = try Harness()
        _ = await h.services.queue.replace([T("aaaaaaaaaaa"), T("bbbbbbbbbbb")], index: 0)
        h.youtube.radio["seedseedsee"] = (0..<30).map { T("radio\(String(format: "%06d", $0))", "Song \($0)", "Artist \($0)") }
        let q = try await h.services.queue.startRadio(from: T("seedseedsee", "Seed", "Band"))
        #expect(q.index == 0 && q.current?.track.videoId == "seedseedsee" && q.items.count == 31)
    }

    @Test func aFailedRadioLeavesTheQueueAlone() async throws {
        let h = try Harness()
        let before = await h.services.queue.replace([T("aaaaaaaaaaa"), T("seedseedsee")], index: 1)
        // The recommender swallows a failed fetch into an empty list: up next isn't wiped.
        await #expect(throws: YTPError.self) { _ = try await h.services.queue.startRadio(from: T("seedseedsee")) }
        #expect(await h.services.queue.current() == before)
    }

    @Test func autofillTriggersWhenFewRemain() async throws {
        let h = try Harness()
        h.youtube.radio["lastlastlas"] = (0..<20).map { T("fill\(String(format: "%07d", $0))", "F\($0)", "Artist \($0)") }
        _ = await h.services.queue.replace([T("firstfirstf"), T("lastlastlas")], index: 0)
        for _ in 0..<50 {
            if await h.services.queue.current().items.count > 2 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let q = await h.services.queue.current()
        #expect(q.items.count == 2 + 15 && q.items.dropFirst(2).allSatisfy(\.auto))
        // plenty remaining: no top-up
        let h2 = try Harness()
        _ = await h2.services.queue.replace((0..<5).map { T("p\($0)") }, index: 0)
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(await h2.services.queue.current().items.count == 5)
    }

    @Test func autoplayOffNoAutofill() async throws {
        let h = try Harness()
        _ = await h.services.queue.setAutoplay(false)
        h.youtube.radio["onlyone0000"] = [T("zzzzzzzzzz")]
        _ = await h.services.queue.replace([T("onlyone0000")], index: 0)
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(await h.services.queue.current().items.count == 1)
    }

    @Test func artUpdateBumpsVersion() async throws {
        let h = try Harness()
        _ = await h.services.queue.setAutoplay(false)
        let v0 = await h.services.queue.replace([T("a")], index: 0).version
        await h.services.queue.updateTrackArt(videoId: "a", thumbnail: "https://art")
        let q = await h.services.queue.current()
        #expect(q.version == v0 + 1 && q.items[0].track.thumbnail == "https://art")
    }

    @Test func profileSwitchKeepsSeparateQueues() async throws {
        let h = try Harness()
        _ = await h.services.queue.setAutoplay(false)
        _ = await h.services.queue.replace([T("main1")], index: 0)
        let vMain = await h.services.queue.current().version
        let info = try await h.services.profiles.setActive(.fresh)
        #expect(info.active == .fresh && info.freshStartedAt != nil)
        let fresh = await h.services.queue.current()
        #expect(fresh.items.isEmpty && fresh.profile == .fresh && fresh.version > vMain)
        _ = await h.services.queue.replace([T("fresh1")], index: 0)
        _ = try await h.services.profiles.setActive(.main)
        let back = await h.services.queue.current()
        #expect(back.items.map(\.track.videoId) == ["main1"] && back.profile == .main)
        _ = try await h.services.profiles.setActive(.fresh)
        #expect(await h.services.queue.current().items.map(\.track.videoId) == ["fresh1"])
        _ = try await h.services.profiles.resetFresh()
        #expect(await h.services.queue.current().items.isEmpty)
        #expect(h.kv.string(SettingsKey.queue(.fresh)) == nil)
    }
}
