import Foundation
import YTPCore

/// Who is waiting for a YouTube request, highest first: a screen the user is looking at, the song that is
/// (about to be) playing, then everything spawned (autofill, matching, imports, revalidation, history pings).
public enum YouTubeLane: Int, Comparable, Sendable, CaseIterable {
    case background = 0
    case playback = 1
    case foreground = 2

    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }

    /// The lane of the current task: an explicit `YouTubeGovernor.lane`, else `RequestContext.priority`.
    public static var current: YouTubeLane {
        if let l = YouTubeGovernor.lane { return l }
        return RequestContext.priority == .background ? .background : .foreground
    }
}

/// How a granted request went (`YouTubeGovernor.report`).
public enum YouTubeOutcome: Sendable, Equatable {
    case success
    /// HTTP 429, 403 "Sorry", "try again later".
    case rateLimited
    /// "Sign in to confirm you're not a bot" (on every client).
    case botCheck
    /// 5xx, 403, unreadable answers: counted towards the consecutive-failure trip.
    case failure
    /// Offline, cancelled, 404 and other answers that say nothing about YouTube's mood.
    case neutral
}

/// Limits of the governor. Defaults are deliberately below what one person browsing music.youtube.com does.
public struct YouTubeGovernorLimits: Sendable, Equatable {
    /// Token bucket: at most `burst` requests back to back, refilled one per `refillSeconds`.
    public var burst: Double = 6
    public var refillSeconds: Double = 4
    /// Minimum gap between any two requests, stretched by up to `jitter` (0.5 = +0…50 %).
    public var minSpacing: Double = 1.2
    public var jitter: Double = 0.5
    /// Background requests: at least this far apart (or the import pace when slower), and only while more than
    /// `backgroundReserve` tokens are left, so a tap never waits behind an import.
    public var backgroundSpacing: Double = 8
    public var backgroundReserve: Double = 3
    /// Global cooldown after the 1st, 2nd, … trip (bot check, 429, "try again later", failure streak).
    public var cooldowns: [Double] = [60, 300, 900, 1800, 3600]
    /// Strikes are forgotten after this long without a trip.
    public var strikeMemory: Double = 1800
    /// Consecutive failures that trip a cooldown.
    public var failureStreak: Int = 5
    /// During a cooldown a screen waits at most this long (else it gets the cache / a calm error);
    /// playback a little longer.
    public var foregroundMaxWait: Double = 5
    public var playbackMaxWait: Double = 15
    /// At most one "resting" toast per this many seconds.
    public var toastInterval: Double = 120

    public init() {}
}

/// The ONE gate every YouTube request goes through: InnerTube metadata (browse/search/next/player/account),
/// history pings and the signature-timestamp page, and every stream resolve (InnerTube ladder or yt-dlp,
/// via `GovernedStreamResolver`). It provides:
/// - a token bucket (burst + refill) and a jittered minimum spacing between requests;
/// - priority lanes (foreground > playback > background) with a token reserve that background can't touch;
/// - a global exponential cooldown on bot checks / 429 / "try again later" / failure streaks, persisted across
///   launches. While cooling down background work is paused (it waits), foreground and playback get
///   `.rateLimited` at once (callers fall back to cached/stale answers) and the user sees one calm toast.
/// Coalescing of identical requests lives in the callers (InnerTube body key, video id for resolves), which
/// acquire once per shared flight.
public actor YouTubeGovernor {
    /// Explicit lane for a task (stream resolves run as `.playback`).
    @TaskLocal public static var lane: YouTubeLane?

    public static let restingMessage = "YouTube asked us to slow down, so YTP is resting for a few minutes. Saved results are shown meanwhile."
    public static let deniedMessage = "YouTube is resting for a few minutes (it was getting too many requests from this device)"

    static let keyUntil = "ytgov.cooldown_until"
    static let keyStrikes = "ytgov.strikes"
    static let keyLastTrip = "ytgov.last_trip"

    public nonisolated let limits: YouTubeGovernorLimits
    let clock: any Clock
    let random: any RandomSource
    nonisolated let settings: (any KeyValueStore)?
    let notifier: any UserNotifying
    let log: YouTubeRequestLog?

    private struct Waiter {
        let id: UInt64
        var lane: YouTubeLane
        let label: String
        let cont: CheckedContinuation<Void, Error>
    }

    private var tokens: Double
    private var refilledAt: Date
    private var spacingUntil: Date?
    private var backgroundUntil: Date?
    private var cooldownUntil: Date?
    private var strikes = 0
    private var lastTrip: Date?
    private var failures = 0
    private var lastToast: Date?

    private var waiters: [Waiter] = []
    private var cancelled = Set<UInt64>()
    private nonisolated let tickets = TicketCounter()
    private var pumping = false
    private var held = false
    private var nap: Task<Void, Never>?
    private var napLane: YouTubeLane?

    /// Grant times (unix s) and lanes, newest last (diagnostics, tests).
    public private(set) var grants: [(at: Double, lane: YouTubeLane, label: String)] = []
    public private(set) var denied = 0

    public init(clock: any Clock, random: any RandomSource = SystemRandom(), settings: (any KeyValueStore)? = nil,
                notifier: any UserNotifying = SilentNotifier(), limits: YouTubeGovernorLimits = YouTubeGovernorLimits(),
                log: YouTubeRequestLog? = nil) {
        self.clock = clock
        self.random = random
        self.settings = settings
        self.notifier = notifier
        self.limits = limits
        self.log = log
        tokens = limits.burst
        refilledAt = clock.now()
        if let s = settings {
            if let u = s.int(Self.keyUntil) { cooldownUntil = Date(timeIntervalSince1970: TimeInterval(u)) }
            strikes = s.int(Self.keyStrikes) ?? 0
            lastTrip = s.int(Self.keyLastTrip).map { Date(timeIntervalSince1970: TimeInterval($0)) }
        }
    }

    // MARK: State

    /// Seconds of cooldown left, nil when YouTube may be asked.
    public func cooldownRemaining() -> Double? {
        guard let u = cooldownUntil else { return nil }
        let left = u.timeIntervalSince(clock.now())
        return left > 0 ? left : nil
    }

    public func isCoolingDown() -> Bool { cooldownRemaining() != nil }
    public var currentStrikes: Int { strikes }
    public var queued: Int { waiters.count }

    // MARK: Acquire

    /// Waits for a slot in `lane` (default: the task's). Throws `.rateLimited` when a foreground/playback request
    /// would have to wait out a cooldown, `.cancelled` when the task is cancelled while queued.
    /// `ticket` lets a coalesced flight raise its lane while still queued (`promote`).
    public func acquire(_ lane: YouTubeLane? = nil, label: String = "", ticket: UInt64? = nil) async throws {
        let lane = lane ?? YouTubeLane.current
        try Task.checkCancellation()
        if lane != .background, let left = cooldownRemaining(), left > maxWait(lane) {
            deny(label)
            throw YTPError.rateLimited(Self.deniedMessage)
        }
        let id = ticket ?? newTicket()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                if cancelled.remove(id) != nil {
                    cont.resume(throwing: YTPError.cancelled)
                    return
                }
                waiters.append(Waiter(id: id, lane: lane, label: label, cont: cont))
                if let n = napLane, lane > n { nap?.cancel() }
                startPump()
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    /// A ticket for `acquire(ticket:)` / `promote`.
    public nonisolated func newTicket() -> UInt64 { tickets.next() }

    /// A higher-lane caller joined a queued flight: move it up.
    public func promote(_ ticket: UInt64, to lane: YouTubeLane) {
        guard let i = waiters.firstIndex(where: { $0.id == ticket }), waiters[i].lane < lane else { return }
        waiters[i].lane = lane
        if let n = napLane, lane > n { nap?.cancel() }
    }

    private func cancel(_ id: UInt64) {
        if let i = waiters.firstIndex(where: { $0.id == id }) {
            waiters.remove(at: i).cont.resume(throwing: YTPError.cancelled)
        } else {
            cancelled.insert(id)
        }
    }

    private func maxWait(_ lane: YouTubeLane) -> Double {
        switch lane {
        case .foreground: return limits.foregroundMaxWait
        case .playback: return limits.playbackMaxWait
        case .background: return .infinity
        }
    }

    // MARK: Pump

    private func startPump() {
        guard !pumping, !held, !waiters.isEmpty else { return }
        pumping = true
        Task { await pump() }
    }

    private func pump() async {
        while !held, let i = pick() {
            let now = clock.now()
            refill(now)
            let w = waiters[i]
            let ready = readyAt(w.lane, now: now)
            if ready > now {
                let wait = ready.timeIntervalSince(now)
                let sleeper = Task { [clock] in _ = try? await clock.sleep(seconds: wait) }
                nap = sleeper
                napLane = w.lane
                await sleeper.value
                nap = nil
                napLane = nil
                continue
            }
            waiters.remove(at: i)
            grant(w, now: now)
        }
        pumping = false
        // A waiter may have arrived while the last grant was being made.
        if !held && !waiters.isEmpty { startPump() }
    }

    /// Highest lane first, then arrival order.
    private func pick() -> Int? {
        var best: Int?
        for i in waiters.indices where best == nil || waiters[i].lane > waiters[best!].lane { best = i }
        return best
    }

    private func refill(_ now: Date) {
        let dt = now.timeIntervalSince(refilledAt)
        if dt > 0 {
            tokens = min(limits.burst, tokens + dt / limits.refillSeconds)
            refilledAt = now
        }
    }

    /// The earliest time a request of `lane` may go.
    private func readyAt(_ lane: YouTubeLane, now: Date) -> Date {
        var t = now
        if let u = cooldownUntil, u > t { t = u }
        if let s = spacingUntil, s > t { t = s }
        let need = lane == .background ? 1 + limits.backgroundReserve : 1
        if tokens < need { t = max(t, now.addingTimeInterval((need - tokens) * limits.refillSeconds)) }
        if lane == .background, let b = backgroundUntil, b > t { t = b }
        return t
    }

    private func grant(_ w: Waiter, now: Date) {
        tokens -= 1
        spacingUntil = now.addingTimeInterval(limits.minSpacing * (1 + limits.jitter * random.unit()))
        if w.lane == .background {
            backgroundUntil = now.addingTimeInterval(backgroundGap() * (1 + limits.jitter * random.unit()))
        }
        grants.append((now.timeIntervalSince1970, w.lane, w.label))
        if grants.count > 500 { grants.removeFirst(grants.count - 500) }
        w.cont.resume()
    }

    /// The slower of the governor's background spacing and the user's import pace (spec-server 2.2).
    private func backgroundGap() -> Double {
        let pace = settings.flatMap { Prefs.ImportPace(rawValue: $0.string(SettingsKey.importPace) ?? "") } ?? .slow
        return max(limits.backgroundSpacing, Double(pace.baseGapMs) / 1000)
    }

    // MARK: Outcomes

    /// Feeds back how a granted request went; bot checks, 429s and failure streaks start a cooldown.
    public func report(_ outcome: YouTubeOutcome, label: String = "") {
        let now = clock.now()
        switch outcome {
        case .success:
            failures = 0
            if strikes > 0, let t = lastTrip, now.timeIntervalSince(t) > limits.strikeMemory, cooldownRemaining() == nil {
                strikes = 0
                persist()
            }
        case .rateLimited, .botCheck:
            failures = 0
            trip(label.isEmpty ? "\(outcome)" : label)
        case .failure:
            failures += 1
            if failures >= limits.failureStreak {
                failures = 0
                trip("\(limits.failureStreak) failed requests in a row")
            }
        case .neutral:
            break
        }
    }

    /// Starts (or keeps) the global cooldown. Requests already in flight when it trips don't escalate it again.
    public func trip(_ reason: String) {
        let now = clock.now()
        if cooldownRemaining() != nil { return }
        if let t = lastTrip, now.timeIntervalSince(t) > limits.strikeMemory { strikes = 0 }
        let secs = limits.cooldowns[min(strikes, limits.cooldowns.count - 1)]
        strikes += 1
        lastTrip = now
        cooldownUntil = now.addingTimeInterval(secs)
        persist()
        Log.warn("YouTube is limiting this device (\(reason)); pausing YouTube requests for \(Int(secs)) s")
        log?.record(kind: "cooldown", endpoint: "governor", detail: reason, outcome: "tripped", status: nil, ms: Int(secs * 1000),
                    attempt: strikes, error: nil, at: clock.unixNow())
        toast(Self.restingMessage, force: true)
        // Screens and players queued behind the cooldown get their answer now (cache / calm error), not later.
        for w in waiters where w.lane != .background && secs > maxWait(w.lane) {
            w.cont.resume(throwing: YTPError.rateLimited(Self.deniedMessage))
        }
        waiters.removeAll { $0.lane != .background && secs > maxWait($0.lane) }
        nap?.cancel()
    }

    /// Clears the cooldown (Settings "Try YouTube again", tests).
    public func resetCooldown() {
        cooldownUntil = nil
        strikes = 0
        failures = 0
        persist()
        nap?.cancel()
        startPump()
    }

    /// A screen got a cached answer because of the cooldown: one calm toast now and then.
    public func servedStale() { toast(Self.restingMessage, force: false) }

    private func deny(_ label: String) {
        denied += 1
        toast(Self.restingMessage, force: false)
    }

    private func toast(_ message: String, force: Bool) {
        let now = clock.now()
        if !force, let t = lastToast, now.timeIntervalSince(t) < limits.toastInterval { return }
        lastToast = now
        notifier.toast(message)
    }

    private func persist() {
        guard let s = settings else { return }
        s.set(Self.keyUntil, cooldownUntil.map { String(Int($0.timeIntervalSince1970.rounded(.up))) })
        s.set(Self.keyStrikes, strikes > 0 ? String(strikes) : nil)
        s.set(Self.keyLastTrip, lastTrip.map { String(Int($0.timeIntervalSince1970)) })
    }

    // MARK: Test hooks

    /// Stops granting (requests queue up) until `resume()`.
    func hold() { held = true }

    func resume() {
        held = false
        startPump()
    }

    /// Lanes of the queued requests in arrival order.
    func queuedLanes() -> [YouTubeLane] { waiters.map(\.lane) }
}

/// Unique ids for queued requests, handed out without hopping onto the actor.
final class TicketCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 0
    func next() -> UInt64 { lock.withLock { value += 1; return value } }
}
