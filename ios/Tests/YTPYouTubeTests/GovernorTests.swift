import Foundation
import Testing
import YTPCore
@testable import YTPYouTube

final class CountingNotifier: UserNotifying, @unchecked Sendable {
    private let lock = NSLock()
    private var list: [String] = []
    var messages: [String] { lock.withLock { list } }
    func toast(_ message: String) { lock.withLock { list.append(message) } }
}

private func waitUntil(_ cond: @Sendable () async -> Bool) async {
    for _ in 0..<2000 {
        if await cond() { return }
        await Task.yield()
    }
}

@Suite struct GovernorTests {
    func make(_ clock: ManualClock = ManualClock(), settings: MemoryKV = MemoryKV(), notifier: CountingNotifier = CountingNotifier()) -> YouTubeGovernor {
        YouTubeGovernor(clock: clock, random: SeededRandom(seed: 5), settings: settings, notifier: notifier)
    }

    @Test func spacingWithJitterAndBurstThenRefill() async throws {
        let clock = ManualClock()
        let g = make(clock)
        for i in 0..<20 { try await g.acquire(.foreground, label: "\(i)") }
        let times = await g.grants.map(\.at)
        #expect(times.count == 20)
        let gaps = zip(times.dropFirst(), times).map { $0 - $1 }
        // Never closer than the minimum spacing, never more jitter than 50 %.
        #expect(gaps.allSatisfy { $0 >= 1.2 })
        #expect(gaps.prefix(5).allSatisfy { $0 <= 1.8 + 1e-9 })
        // Past the 6-request burst the bucket refills one token per 4 s.
        #expect(times.last! - times.first! >= Double(20 - 6) * 4 - 6)
        // No 10 s window holds more than the burst plus what refills in it.
        for i in times.indices {
            let inWindow = times[i...].prefix { $0 - times[i] < 10 }.count
            #expect(inWindow <= 6 + 3)
        }
    }

    @Test func prioritiesForegroundThenPlaybackThenBackground() async throws {
        let g = make()
        await g.hold()
        let bg = Task { try await g.acquire(.background, label: "bg") }
        await waitUntil { await g.queued == 1 }
        let pb = Task { try await g.acquire(.playback, label: "pb") }
        await waitUntil { await g.queued == 2 }
        let fg = Task { try await g.acquire(.foreground, label: "fg") }
        await waitUntil { await g.queued == 3 }
        #expect(await g.queuedLanes() == [.background, .playback, .foreground])
        await g.resume()
        try await bg.value; try await pb.value; try await fg.value
        #expect(await g.grants.map(\.label) == ["fg", "pb", "bg"])
    }

    @Test func backgroundKeepsAReserveAndItsOwnSpacing() async throws {
        let clock = ManualClock()
        let g = make(clock)
        let t0 = clock.now().timeIntervalSince1970
        // Two background requests: the second waits the background gap (≥ 8 s), not just the 1.2 s spacing.
        try await g.acquire(.background, label: "b1")
        try await g.acquire(.background, label: "b2")
        var grants = await g.grants
        #expect(grants[1].at - grants[0].at >= 8)
        // Foreground drains the bucket; background then waits until 4 tokens (1 + reserve 3) are back.
        for i in 0..<5 { try await g.acquire(.foreground, label: "f\(i)") }
        try await g.acquire(.background, label: "b3")
        grants = await g.grants
        let lastFg = grants[grants.count - 2].at
        #expect(grants.last!.label == "b3")
        #expect(grants.last!.at - lastFg >= 4 * 1.5)
        #expect(grants.last!.at > t0)
    }

    @Test func promoteMovesAQueuedFlightUp() async throws {
        let g = make()
        await g.hold()
        let ticket = g.newTicket()
        let a = Task { try await g.acquire(.background, label: "shared", ticket: ticket) }
        await waitUntil { await g.queued == 1 }
        let b = Task { try await g.acquire(.playback, label: "pb") }
        await waitUntil { await g.queued == 2 }
        await g.promote(ticket, to: .foreground)
        await g.resume()
        try await a.value; try await b.value
        #expect(await g.grants.map(\.label) == ["shared", "pb"])
    }

    @Test func cancelledWaiterLeavesTheQueue() async throws {
        let g = make()
        await g.hold()
        let t = Task { try await g.acquire(.foreground, label: "x") }
        await waitUntil { await g.queued == 1 }
        t.cancel()
        await waitUntil { await g.queued == 0 }
        await #expect(throws: YTPError.self) { try await t.value }
        await g.resume()
        #expect(await g.grants.isEmpty)
    }

    @Test func cooldownEscalatesPausesBackgroundAndDeniesScreens() async throws {
        let clock = ManualClock()
        let notifier = CountingNotifier()
        let g = make(clock, notifier: notifier)
        await g.report(.botCheck)
        #expect(await g.cooldownRemaining() == 60)
        #expect(notifier.messages == [YouTubeGovernor.restingMessage])
        // Another refusal from a request that was already in flight doesn't escalate.
        await g.report(.rateLimited)
        #expect(await g.currentStrikes == 1)
        // A screen gets an answer at once (the cache serves it); the toast isn't repeated.
        do {
            try await g.acquire(.foreground)
            Issue.record("expected throw")
        } catch let e as YTPError {
            guard case .rateLimited = e else { Issue.record("wrong error \(e)"); return }
        }
        await #expect(throws: YTPError.self) { try await g.acquire(.playback) }
        #expect(notifier.messages.count == 1)
        #expect(await g.denied == 2)
        // Background waits until the cooldown is over.
        let start = clock.now()
        try await g.acquire(.background, label: "bg")
        #expect(await g.grants.last!.at >= start.timeIntervalSince1970 + 60)
        // The next trip lasts longer: 60 s, 300 s, 900 s …
        await g.report(.rateLimited)
        #expect(await g.cooldownRemaining() == 300)
        clock.advance(301)
        for _ in 0..<5 { await g.report(.failure) } // a failure streak trips too
        #expect(await g.cooldownRemaining() == 900)
        // Strikes are forgotten after 30 quiet minutes.
        clock.advance(900 + 1800 + 1)
        await g.report(.success)
        #expect(await g.currentStrikes == 0)
    }

    @Test func shortCooldownLetsScreensWait() async throws {
        let clock = ManualClock()
        var limits = YouTubeGovernorLimits()
        limits.cooldowns = [4]
        let g = YouTubeGovernor(clock: clock, random: SeededRandom(seed: 1), limits: limits)
        await g.report(.rateLimited)
        let start = clock.now()
        try await g.acquire(.foreground)
        #expect(clock.now().timeIntervalSince(start) >= 4)
    }

    @Test func cooldownSurvivesARelaunch() async throws {
        let clock = ManualClock()
        let settings = MemoryKV()
        let g = make(clock, settings: settings)
        await g.report(.botCheck)
        await g.report(.success)
        clock.advance(61)
        await g.report(.botCheck) // second strike: 300 s
        clock.advance(100)
        let relaunched = make(clock, settings: settings)
        #expect(await relaunched.isCoolingDown())
        let left = try #require(await relaunched.cooldownRemaining())
        #expect(left > 199 && left <= 201)
        #expect(await relaunched.currentStrikes == 2)
        await #expect(throws: YTPError.self) { try await relaunched.acquire(.foreground) }
        await relaunched.resetCooldown()
        #expect(make(clock, settings: settings).currentStrikesSync == 0)
    }
}

extension YouTubeGovernor {
    nonisolated var currentStrikesSync: Int { settings?.int(Self.keyStrikes) ?? 0 }
}

// MARK: - Governed stream resolver

final class FakeResolver: YouTubeStreamResolver, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [String] = []
    var error: YTPError?
    let clock: any Clock
    init(clock: any Clock) { self.clock = clock }
    var calls: [String] { lock.withLock { _calls } }

    func resolve(videoId: String, level: AudioLevel, options: ResolveOptions) async throws -> ResolvedAudio {
        lock.withLock { _calls.append("\(videoId)|\(level.rawValue)") }
        try await Task.sleep(nanoseconds: 20_000_000)
        if let e = lock.withLock({ error }) { throw e }
        return ResolvedAudio(videoId: videoId, url: URL(string: "https://x.googlevideo.com/videoplayback?id=\(videoId)")!, itag: 140,
                             mime: "audio/mp4", expiresAt: clock.now().addingTimeInterval(6 * 3600 - 300), client: .visionOS)
    }

    func invalidate(videoId: String) async {}
}

@Suite struct GovernedResolverTests {
    struct Rig {
        let clock = ManualClock()
        let store = MemoryCache()
        let inner: FakeResolver
        let governor: YouTubeGovernor
        let resolver: GovernedStreamResolver
        init() {
            inner = FakeResolver(clock: clock)
            governor = YouTubeGovernor(clock: clock, random: SeededRandom(seed: 2))
            resolver = GovernedStreamResolver(inner, governor: governor, store: store, clock: clock)
        }
        func again() -> GovernedStreamResolver { GovernedStreamResolver(inner, governor: governor, store: store, clock: clock) }
    }

    @Test func oneResolvePerVideoAtATime() async throws {
        let r = Rig()
        async let a = r.resolver.resolve(videoId: "aaaaaaaaaaa", level: .high, options: .default)
        async let b = r.resolver.resolve(videoId: "aaaaaaaaaaa", level: .high, options: .default)
        async let c = r.resolver.resolve(videoId: "aaaaaaaaaaa", level: .high, options: ResolveOptions(bypassCache: true))
        _ = try await (a, b, c)
        #expect(r.inner.calls == ["aaaaaaaaaaa|high"])
        // Warm-up, preload and load later: all from the cache.
        for _ in 0..<3 { _ = try await r.resolver.resolve(videoId: "aaaaaaaaaaa", level: .high, options: .default) }
        #expect(r.inner.calls.count == 1)
        #expect(await r.governor.grants.map(\.lane) == [.playback])
    }

    @Test func cachedUntilShortlyBeforeExpiryAndAcrossLaunches() async throws {
        let r = Rig()
        _ = try await r.resolver.resolve(videoId: "bbbbbbbbbbb", level: .high, options: .default)
        // A relaunch (new wrapper, same api_cache) doesn't resolve the restored song again.
        _ = try await r.again().resolve(videoId: "bbbbbbbbbbb", level: .high, options: .default)
        #expect(r.inner.calls.count == 1)
        // 5 h 50 min later the URL has < 5 min (+ the resolver's 5 min) left: resolved again.
        r.clock.advance(6 * 3600 - 300 - 299)
        _ = try await r.resolver.resolve(videoId: "bbbbbbbbbbb", level: .high, options: .default)
        #expect(r.inner.calls.count == 2)
        // invalidate drops memory and the stored copy.
        await r.resolver.invalidate(videoId: "bbbbbbbbbbb")
        _ = try await r.again().resolve(videoId: "bbbbbbbbbbb", level: .high, options: .default)
        #expect(r.inner.calls.count == 3)
    }

    @Test func negativeResultsAreCachedBriefly() async throws {
        let r = Rig()
        r.inner.error = .videoGone("gone")
        await #expect(throws: YTPError.self) { try await r.resolver.resolve(videoId: "ccccccccccc", level: .high, options: .default) }
        await #expect(throws: YTPError.self) { try await r.resolver.resolve(videoId: "ccccccccccc", level: .high, options: .default) }
        #expect(r.inner.calls.count == 1)
        r.clock.advance(1801)
        r.inner.error = nil
        _ = try await r.resolver.resolve(videoId: "ccccccccccc", level: .high, options: .default)
        #expect(r.inner.calls.count == 2)
    }

    @Test func refusalTripsTheGovernorAndCacheCoversTheCooldown() async throws {
        let r = Rig()
        _ = try await r.resolver.resolve(videoId: "ddddddddddd", level: .high, options: .default)
        r.inner.error = .rateLimited("Sign in to confirm you're not a bot")
        await #expect(throws: YTPError.self) { try await r.resolver.resolve(videoId: "eeeeeeeeeee", level: .high, options: .default) }
        #expect(await r.governor.isCoolingDown())
        // Another song: no request during the cooldown.
        await #expect(throws: YTPError.self) { try await r.resolver.resolve(videoId: "fffffffffff", level: .high, options: .default) }
        #expect(r.inner.calls.count == 2)
        // A song resolved before, asked at another quality: the cached URL plays.
        let any = try await r.resolver.resolve(videoId: "ddddddddddd", level: .low, options: .default)
        #expect(any.videoId == "ddddddddddd")
        #expect(r.inner.calls.count == 2)
    }

    @Test func perVideoBudgetStopsRecoveryLoops() async throws {
        let r = Rig()
        for _ in 0..<4 { _ = try await r.resolver.resolve(videoId: "ggggggggggg", level: .high, options: ResolveOptions(bypassCache: true)) }
        await #expect(throws: YTPError.self) {
            try await r.resolver.resolve(videoId: "ggggggggggg", level: .high, options: ResolveOptions(bypassCache: true))
        }
        #expect(r.inner.calls.count == 4)
        r.clock.advance(601)
        _ = try await r.resolver.resolve(videoId: "ggggggggggg", level: .high, options: ResolveOptions(bypassCache: true))
        #expect(r.inner.calls.count == 5)
    }

    @Test func wrappingIsIdempotentAndNestedPassesThrough() async throws {
        let stack = YouTubeStack(http: FakeTransport { _ in HTTPResponse(status: 500) }, settings: MemoryKV(), secrets: InMemorySecretStore(),
                                 cache: MemoryCache(), clock: ManualClock(), random: SeededRandom(seed: 1), changes: ChangeBroadcaster())
        #expect(stack.governed(stack.streams) as? GovernedStreamResolver === stack.streams as? GovernedStreamResolver)
        let r = Rig()
        let outer = GovernedStreamResolver(r.resolver, governor: r.governor, store: nil, clock: r.clock)
        _ = try await outer.resolve(videoId: "hhhhhhhhhhh", level: .high, options: .default)
        #expect(r.inner.calls.count == 1)
        #expect(await r.governor.grants.count == 1) // one slot, not two
    }
}
