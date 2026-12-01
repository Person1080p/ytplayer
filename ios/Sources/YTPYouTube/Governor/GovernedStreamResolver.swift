import Foundation
import YTPCore

/// Wraps ANY `YouTubeStreamResolver` (the InnerTube ladder, the embedded yt-dlp one, or a fallback chain of both)
/// so stream resolves obey the governor (spec: docs/YOUTUBE-BUDGET.md):
/// - a resolved stream is reused until shortly before its googlevideo `expire` (memory + `api_cache`, so a relaunch
///   doesn't resolve the restored song again);
/// - one resolve per video at a time: concurrent asks (warm-up, preload, load) share it;
/// - failures that won't change soon are cached briefly (gone / age-gated 30 min, unplayable 2 min);
/// - every network resolve takes a `.playback` governor slot (background when the task says so) and reports
///   its outcome, so a bot check or 429 here pauses all YouTube traffic;
/// - at most `perVideoBudget` network resolves per video per 10 min (recovery and 403 loops can't hammer);
/// - during a cooldown a cached resolution at another quality is better than nothing.
/// Nested wrappers pass straight through, so wrapping a chain that already contains a wrapped resolver is safe.
public final class GovernedStreamResolver: YouTubeStreamResolver, Sendable {
    /// Set while a governed resolve runs; the inner resolver's own HTTP (see `GovernedTransport`) uses its slot.
    @TaskLocal static var slot: ResolveSlot?

    /// A cached URL is used only while it has at least this long left (the resolver already took 5 min off).
    static let expiryMargin: TimeInterval = 300
    static let goneTTL: TimeInterval = 1800
    static let unplayableTTL: TimeInterval = 120
    static let perVideoBudget = 4
    static let budgetWindow: TimeInterval = 600

    let inner: any YouTubeStreamResolver
    let governor: YouTubeGovernor
    let store: (any ResponseCacheStore)?
    let clock: any Clock
    let state: ResolveState

    public init(_ inner: any YouTubeStreamResolver, governor: YouTubeGovernor, store: (any ResponseCacheStore)?, clock: any Clock) {
        self.inner = inner
        self.governor = governor
        self.store = store
        self.clock = clock
        self.state = ResolveState()
    }

    static func storeKey(_ videoId: String, _ level: AudioLevel) -> String { "yt:stream:\(videoId):\(level.rawValue)" }

    public func resolve(videoId: String, level: AudioLevel, options: ResolveOptions) async throws -> ResolvedAudio {
        if let slot = Self.slot {
            // Nested inside another governed resolve (e.g. the InnerTube fallback of the yt-dlp chain): the outer
            // slot paid for the first resolver's requests, so this one's requests take slots of their own.
            _ = slot.take()
            return try await inner.resolve(videoId: videoId, level: level, options: options)
        }
        for _ in 0..<3 {
            if !options.bypassCache {
                if let hit = await cached(videoId, level) { return hit }
                if let e = await state.negative(videoId, now: clock.now()) { throw e }
            }
            // One resolve per video at a time: join a running one (its answer is seconds old, so it also serves a
            // recovery's bypass), or start ours.
            let (task, flightLevel, leader) = await state.flight(videoId, level) { [self] in
                Task { try await self.network(videoId: videoId, level: level, options: options) }
            }
            if leader || flightLevel == level { return try await task.value }
            _ = try? await task.value
        }
        throw YTPError.unavailable("YouTube can't play this song right now")
    }

    public func invalidate(videoId: String) async {
        await state.invalidate(videoId)
        if let store { for l in AudioLevel.allCases { store.put(Self.storeKey(videoId, l), value: "", expiresAt: 0) } }
        await inner.invalidate(videoId: videoId)
    }

    // MARK: Cache

    private func usable(_ r: ResolvedAudio) -> Bool {
        r.expiresAt.timeIntervalSince(clock.now()) > Self.expiryMargin
    }

    func cached(_ videoId: String, _ level: AudioLevel) async -> ResolvedAudio? {
        if let r = await state.get(videoId, level), usable(r) { return r }
        guard let store, let e = store.entry(Self.storeKey(videoId, level)), e.expiresAt > clock.unixNow(),
              let r = try? JSONDecoder().decode(ResolvedAudio.self, from: Data(e.value.utf8)), usable(r) else { return nil }
        await state.put(r, level)
        return r
    }

    private func save(_ r: ResolvedAudio, _ level: AudioLevel) async {
        await state.put(r, level)
        guard let store, !r.isLive, let data = try? JSONEncoder().encode(r) else { return }
        store.put(Self.storeKey(r.videoId, level), value: String(decoding: data, as: UTF8.self),
                  expiresAt: Int(r.expiresAt.timeIntervalSince1970 - Self.expiryMargin))
    }

    // MARK: Network

    private func network(videoId: String, level: AudioLevel, options: ResolveOptions) async throws -> ResolvedAudio {
        let now = clock.now()
        guard await state.spend(videoId, now: now, budget: Self.perVideoBudget, window: Self.budgetWindow) else {
            throw YTPError.unavailable("YouTube keeps refusing this song right now; try again in a few minutes")
        }
        let lane = YouTubeGovernor.lane ?? (RequestContext.priority == .background ? .background : .playback)
        do {
            try await governor.acquire(lane, label: "resolve \(videoId)")
        } catch let e as YTPError {
            // Cooling down: any still-valid resolution of this song beats an error.
            if case .rateLimited = e, let any = await anyLevel(videoId) { return any }
            throw e
        }
        let slot = ResolveSlot()
        do {
            let r = try await Self.$slot.withValue(slot) {
                try await inner.resolve(videoId: videoId, level: level, options: options)
            }
            await governor.report(.success, label: "resolve")
            await save(r, level)
            return r
        } catch {
            let e = YTPError.wrap(error)
            switch e {
            case .rateLimited:
                await governor.report(.rateLimited, label: "resolve \(videoId) refused")
            case .videoGone, .loginRequired:
                await governor.report(.success)
                await state.remember(videoId, e, until: clock.now().addingTimeInterval(Self.goneTTL))
            case .unavailable, .urlRejected:
                await governor.report(.failure, label: "resolve")
                await state.remember(videoId, e, until: clock.now().addingTimeInterval(Self.unplayableTTL))
            case .http(let status, _):
                await governor.report(status >= 500 || status == 403 ? .failure : .neutral, label: "resolve")
            default:
                await governor.report(.neutral)
            }
            throw e
        }
    }

    private func anyLevel(_ videoId: String) async -> ResolvedAudio? {
        for l in AudioLevel.allCases { if let r = await cached(videoId, l) { return r } }
        return nil
    }
}

/// Marks the governor slot of one governed resolve: the inner resolver's first `/player` call uses it,
/// later ladder steps take slots of their own.
final class ResolveSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var used = false
    /// True the first time.
    func take() -> Bool { lock.withLock { defer { used = true }; return !used } }
}

/// Per-video bookkeeping of `GovernedStreamResolver`.
actor ResolveState {
    private var entries: [String: [AudioLevel: ResolvedAudio]] = [:]
    private var negatives: [String: (error: YTPError, until: Date)] = [:]
    private var flights: [String: (task: Task<ResolvedAudio, Error>, level: AudioLevel)] = [:]
    private var spent: [String: [Date]] = [:]

    func get(_ videoId: String, _ level: AudioLevel) -> ResolvedAudio? { entries[videoId]?[level] }

    func put(_ r: ResolvedAudio, _ level: AudioLevel) {
        entries[r.videoId, default: [:]][level] = r
        negatives[r.videoId] = nil
        if entries.count > 300, let k = entries.keys.first { entries[k] = nil }
    }

    func invalidate(_ videoId: String) {
        entries[videoId] = nil
        negatives[videoId] = nil
    }

    func negative(_ videoId: String, now: Date) -> YTPError? {
        guard let n = negatives[videoId] else { return nil }
        if n.until > now { return n.error }
        negatives[videoId] = nil
        return nil
    }

    func remember(_ videoId: String, _ e: YTPError, until: Date) { negatives[videoId] = (e, until) }

    /// The running resolve of the video, or a new one from `make` (then `leader`).
    func flight(_ videoId: String, _ level: AudioLevel, _ make: @Sendable () -> Task<ResolvedAudio, Error>)
        -> (task: Task<ResolvedAudio, Error>, level: AudioLevel, leader: Bool) {
        if let f = flights[videoId] { return (f.task, f.level, false) }
        let t = make()
        flights[videoId] = (t, level)
        Task { _ = try? await t.value; self.finish(videoId, t) }
        return (t, level, true)
    }

    private func finish(_ videoId: String, _ t: Task<ResolvedAudio, Error>) {
        if flights[videoId]?.task == t { flights[videoId] = nil }
    }

    /// Records one network resolve of the video; false when its budget for the window is used up.
    func spend(_ videoId: String, now: Date, budget: Int, window: TimeInterval) -> Bool {
        var list = (spent[videoId] ?? []).filter { now.timeIntervalSince($0) < window }
        guard list.count < budget else { spent[videoId] = list; return false }
        list.append(now)
        spent[videoId] = list
        if spent.count > 500 { spent = spent.filter { !$0.value.isEmpty && now.timeIntervalSince($0.value.last!) < window } }
        return true
    }
}

/// HTTP for the InnerTube stream resolver: each `/player` call beyond the first of a governed resolve takes its own
/// governor slot (a bot-checked ladder step is a request like any other), 429 / "Sorry" trip the cooldown, and
/// while the governor cools down a ladder step is answered with a local 429 so the ladder stops at once.
/// CDN traffic (googlevideo probes) passes through untouched.
public final class GovernedTransport: HTTPTransport, Sendable {
    let base: any HTTPTransport
    let governor: YouTubeGovernor

    public init(_ base: any HTTPTransport, governor: YouTubeGovernor) {
        self.base = base
        self.governor = governor
    }

    public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        guard request.url.path.contains("/youtubei/") else { return try await base.send(request) }
        if let slot = GovernedStreamResolver.slot, slot.take() {
            // The resolve's own slot.
        } else {
            do {
                try await governor.acquire(YouTubeGovernor.lane ?? .playback, label: "player step")
            } catch let e as YTPError {
                if case .rateLimited = e { return HTTPResponse(status: 429, body: Data("governor cooldown".utf8)) }
                throw e
            }
        }
        let resp = try await base.send(request)
        if resp.status == 429 || (resp.status == 403 && resp.text.contains("Sorry")) {
            await governor.report(.rateLimited, label: "player refused")
        }
        return resp
    }
}
