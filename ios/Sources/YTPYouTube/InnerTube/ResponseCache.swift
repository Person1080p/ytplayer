import Foundation
import YTPCore

/// `cached(key, ttl, refresh, fetch)` over `ResponseCacheStore` with per-key in-flight dedupe and
/// stale-on-error fallback (spec-server 2.3). Keys: `yt:{profile}:{signedIn}:{kind}:{arg}`.
///
/// Rate-limit additions (docs/YOUTUBE-BUDGET.md):
/// - stale-while-revalidate: an entry that expired less than `staleFor` seconds ago is returned at once and
///   refreshed by one background request (paced and paused by the governor);
/// - while the governor cools down, any stored entry (even a stale one, even for `refresh`) is served without
///   asking YouTube;
/// - "not found" style failures are remembered for `negativeTTL` seconds so a broken id isn't retried in a loop.
public actor ResponseCache {
    static let negativeTTL = 300

    let store: any ResponseCacheStore
    let clock: any Clock
    let log: YouTubeRequestLog?
    let governor: YouTubeGovernor?
    private var busy = Set<String>()
    private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var negatives: [String: (error: YTPError, until: Int)] = [:]
    private var revalidating = Set<String>()
    private var revalidations: [Task<Void, Never>] = []

    public init(store: any ResponseCacheStore, clock: any Clock, log: YouTubeRequestLog? = nil, governor: YouTubeGovernor? = nil) {
        self.store = store
        self.clock = clock
        self.log = log
        self.governor = governor
    }

    public func cached<T: Codable & Sendable>(_ key: String, ttl: Int, refresh: Bool, staleFor: Int = 0,
                                              _ fetch: @escaping @Sendable () async throws -> T) async throws -> T {
        let waited = await acquire(key)
        defer { release(key) }
        // An identical request just finished: its answer is seconds old, use it even for a refresh.
        let refresh = refresh && !waited
        let now = clock.unixNow()
        var stale: (value: T, expiresAt: Int)?
        if let e = store.entry(key), let v = decode(T.self, e.value) {
            if e.expiresAt > now && !refresh {
                event(key, "hit")
                return v
            }
            stale = (v, e.expiresAt)
        }
        if let s = stale {
            if await governor?.isCoolingDown() == true {
                event(key, "stale")
                await governor?.servedStale()
                return s.value
            }
            if !refresh && now - s.expiresAt < staleFor {
                event(key, "stale")
                revalidate(key, ttl: ttl, fetch)
                return s.value
            }
        }
        if !refresh, let n = negatives[key] {
            if n.until > now { throw n.error }
            negatives[key] = nil
        }
        do {
            let v = try await fetch()
            put(key, v, ttl: ttl)
            return v
        } catch {
            let e = YTPError.wrap(error)
            if e != .cancelled, let s = stale {
                event(key, "stale")
                Log.warn("serving cached \(key) after fetch error: \(e.message)")
                return s.value
            }
            if Self.isLasting(e) { negatives[key] = (e, clock.unixNow() + Self.negativeTTL) }
            throw e
        }
    }

    /// Answers that won't change in a few minutes.
    static func isLasting(_ e: YTPError) -> Bool {
        switch e {
        case .notFound, .badRequest: return true
        case .http(let status, _): return (400..<500).contains(status) && status != 429 && status != 403
        default: return false
        }
    }

    private func put<T: Encodable>(_ key: String, _ v: T, ttl: Int) {
        if let data = try? JSONEncoder().encode(v) {
            store.put(key, value: String(decoding: data, as: UTF8.self), expiresAt: clock.unixNow() + ttl)
        }
        negatives[key] = nil
    }

    /// One background refresh per key at a time.
    private func revalidate<T: Codable & Sendable>(_ key: String, ttl: Int, _ fetch: @escaping @Sendable () async throws -> T) {
        guard revalidating.insert(key).inserted else { return }
        let task = Task {
            await RequestContext.$priority.withValue(.background) {
                await RequestContext.$origin.withValue("revalidate") {
                    await YouTubeGovernor.$lane.withValue(.background) {
                        if let v = try? await fetch() { self.stored(key, v, ttl: ttl) } else { self.done(key) }
                    }
                }
            }
        }
        revalidations.append(task)
    }

    private func stored<T: Encodable>(_ key: String, _ v: T, ttl: Int) {
        put(key, v, ttl: ttl)
        done(key)
    }

    private func done(_ key: String) { revalidating.remove(key) }

    /// Waits for background revalidations (tests).
    public func drain() async {
        while !revalidations.isEmpty {
            let tasks = revalidations
            revalidations.removeAll()
            for t in tasks { await t.value }
        }
    }

    /// Stores a value under `key` (by-products of another fetch, e.g. a playlist's header).
    public func store<T: Encodable>(_ key: String, _ v: T, ttl: Int) { put(key, v, ttl: ttl) }

    /// The stored value, fresh or not, if any.
    public func peek<T: Decodable>(_ key: String, as: T.Type) -> (value: T, fresh: Bool)? {
        guard let e = store.entry(key), let v = decode(T.self, e.value) else { return nil }
        return (v, e.expiresAt > clock.unixNow())
    }

    private func decode<T: Decodable>(_ type: T.Type, _ s: String) -> T? {
        try? JSONDecoder().decode(T.self, from: Data(s.utf8))
    }

    private func event(_ key: String, _ outcome: String) {
        log?.record(kind: "cache", endpoint: key, detail: "", outcome: outcome, status: nil, ms: 0, attempt: 0,
                    error: nil, at: clock.unixNow())
    }

    /// Returns true when it had to wait for another fetch of the same key.
    private func acquire(_ key: String) async -> Bool {
        if !busy.contains(key) {
            busy.insert(key)
            return false
        }
        await withCheckedContinuation { waiters[key, default: []].append($0) }
        return true
    }

    /// Hands ownership to the next waiter (the key stays busy) or frees the key.
    private func release(_ key: String) {
        if var w = waiters[key], !w.isEmpty {
            let next = w.removeFirst()
            waiters[key] = w.isEmpty ? nil : w
            next.resume()
        } else {
            busy.remove(key)
        }
    }

    /// Hourly purge: entries expired more than a week ago (stale ones are the error fallback).
    public func purge() {
        store.purge(before: clock.unixNow() - 7 * 86400)
        let now = clock.unixNow()
        negatives = negatives.filter { $0.value.until > now }
    }
}
