import Foundation
import YTPCore

/// Priority for artwork lookups: the currently playing song jumps ahead of list thumbnails and prefetches.
public enum ArtworkPriority: Int, Comparable, Sendable {
    case low = 0
    case high = 1
    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

/// Finds a better cover than the YouTube thumbnail: walks the enabled providers in the user's order, takes the first
/// confident match, caches it per album, and falls back to the thumbnail (`nil` here) when nothing is found.
/// Never throws and never blocks callers that only read the cache.
public final class ArtworkService: @unchecked Sendable {
    public static let defaultTimeout: TimeInterval = 25

    private let settings: any KeyValueStore
    private let store: ArtworkStore
    private let providers: [ArtworkSourceID: any ArtworkProvider]
    private let changes: ChangeBroadcaster?
    private let lock = NSLock()
    private var inflight: [String: Flight] = [:]
    private let slots = ArtworkSlots(limit: 2)
    private let minimum: Double

    private final class Flight: @unchecked Sendable {
        var task: Task<String?, Never>?
        var waiters = 0
    }

    public init(settings: any KeyValueStore, store: ArtworkStore, providers: [any ArtworkProvider],
                minimumConfidence: Double = ArtworkText.minimumConfidence, changes: ChangeBroadcaster? = nil) {
        self.settings = settings; self.store = store; self.minimum = minimumConfidence; self.changes = changes
        var map: [ArtworkSourceID: any ArtworkProvider] = [:]
        for p in providers { map[p.id] = p }
        self.providers = map
    }

    public var sources: [ArtworkSourcePref] { ArtworkSources.load(settings) }

    /// Tracks with their own cover (Plex, Jellyfin, local files) need no lookup.
    public static func wantsLookup(_ t: Track) -> Bool {
        if let th = t.thumbnail, th.hasPrefix("ytp-") { return false }
        if MediaID.libraryItem(t.videoId) != nil { return false }
        return ArtworkText.hasEnough(ArtworkQuery(t))
    }

    /// Instant: the per-track override or cached cover, `nil` when overridden to original, unknown, a miss,
    /// or made under another order / toggles.
    public func cached(for track: Track) -> String? {
        if let ov = store.override(for: track.videoId) {
            return ov.isOriginal ? nil : ov.url
        }
        guard Self.wantsLookup(track) else { return nil }
        let sig = ArtworkSources.signature(sources)
        if case .hit(let url, _)? = store.entry(ArtworkQuery(track).key, signature: sig) { return url }
        return nil
    }

    /// True when a lookup would add nothing (manual override, own cover, or a remembered miss / hit).
    public func isResolved(_ track: Track) -> Bool {
        if store.override(for: track.videoId) != nil { return true }
        guard Self.wantsLookup(track) else { return true }
        return store.entry(ArtworkQuery(track).key, signature: ArtworkSources.signature(sources)) != nil
    }

    /// The better cover, from per-track overrides, the cache, or a provider walk. `nil` = use the thumbnail.
    public func resolve(_ track: Track, priority: ArtworkPriority = .low) async -> String? {
        if let ov = store.override(for: track.videoId) {
            return ov.isOriginal ? nil : ov.url
        }
        guard Self.wantsLookup(track) else { return nil }
        let query = ArtworkQuery(track)
        let list = sources
        let sig = ArtworkSources.signature(list)
        let key = query.key
        switch store.entry(key, signature: sig) {
        case .hit(let url, _)?: return url
        case .miss?: return nil
        case nil: break
        }
        let flight: Flight = lock.withLock {
            if let f = inflight[key + sig] { f.waiters += 1; return f }
            let f = Flight()
            f.waiters = 1
            f.task = Task.detached(priority: priority == .high ? .userInitiated : .utility) { [self] in
                let r = await slots.run(priority: priority) { await self.walk(query, key: key, list: list, signature: sig) }
                lock.withLock { _ = inflight.removeValue(forKey: key + sig) }
                return r
            }
            inflight[key + sig] = f
            return f
        }
        return await withTaskCancellationHandler {
            await flight.task?.value
        } onCancel: {
            // The last interested caller going away (a row scrolled off) stops the lookup.
            let cancel = lock.withLock { () -> Bool in flight.waiters -= 1; return flight.waiters <= 0 }
            if cancel { flight.task?.cancel() }
        }
    }

    /// Fire and forget (the next queue item).
    public func prefetch(_ track: Track) {
        guard !isResolved(track) else { return }
        Task.detached(priority: .background) { [self] in _ = await resolve(track, priority: .low) }
    }

    public func clearCache() { store.clear() }
    public func cachedCount() -> Int { store.count() }

    // MARK: Manual overrides & multi-candidate search

    public func override(for videoId: String) -> ArtworkOverride? {
        store.override(for: videoId)
    }

    public func currentInfo(for track: Track) -> ArtworkCurrentInfo {
        if let ov = store.override(for: track.videoId) {
            if ov.isOriginal {
                return ArtworkCurrentInfo(url: track.thumbnail, sourceLabel: "Original thumbnail (manual)",
                                          isOverridden: true, isOriginalOverride: true, override: ov)
            }
            return ArtworkCurrentInfo(url: ov.url, sourceLabel: "Manual · \(ov.sourceDisplayName)",
                                      isOverridden: true, isOriginalOverride: false, override: ov)
        }
        if Self.wantsLookup(track),
           case .hit(let url, let source)? = store.entry(ArtworkQuery(track).key, signature: ArtworkSources.signature(sources)) {
            return ArtworkCurrentInfo(url: url, sourceLabel: "Automatic · \(source.title)",
                                      isOverridden: false, isOriginalOverride: false)
        }
        let label = Self.wantsLookup(track) ? "Original thumbnail" : "Library cover"
        return ArtworkCurrentInfo(url: track.thumbnail, sourceLabel: label,
                                  isOverridden: false, isOriginalOverride: false)
    }

    public func setOverride(for videoId: String, url: String?, source: String) {
        store.setOverride(videoId: videoId, url: url, source: source)
        changes?.publish(.artwork(videoId: videoId))
    }

    public func setOriginalOverride(for videoId: String) {
        setOverride(for: videoId, url: nil, source: ArtworkOverride.originalSource)
    }

    /// Clears the manual override and deletes the track's cache entry so automatic lookup runs fresh.
    public func resetOverride(for track: Track) {
        store.clearOverride(videoId: track.videoId)
        store.deleteCacheEntry(ArtworkQuery(track).key)
        changes?.publish(.artwork(videoId: track.videoId))
    }

    public func referencesOverrideURL(_ url: String) -> Bool {
        store.referencesOverrideURL(url)
    }

    /// Searches enabled providers in parallel for selectable cover candidates (deduplicated by URL, sorted by
    /// relevance and provider order).
    public func searchCandidates(query: String, track: Track? = nil, perProviderLimit: Int = 8) async -> [ArtworkCandidate] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        let enabled = sources.filter { $0.id != .youtube && $0.on }.map(\.id)
        let order = enabled.isEmpty ? ArtworkSources.defaultOrder.filter { $0 != .youtube } : enabled
        var rank: [ArtworkSourceID: Int] = [:]
        for (i, id) in order.enumerated() { rank[id] = i }

        let all: [ArtworkCandidate] = await withTaskGroup(of: [ArtworkCandidate].self) { group in
            for id in order {
                guard let provider = providers[id] else { continue }
                group.addTask {
                    (try? await provider.search(q, limit: perProviderLimit)) ?? []
                }
            }
            var combined: [ArtworkCandidate] = []
            for await batch in group { combined += batch }
            return combined
        }

        let trackQ = track.map(ArtworkQuery.init)
        var byURL: [String: ArtworkCandidate] = [:]
        for var cand in all where !cand.url.isEmpty {
            if let tq = trackQ {
                let albumHit = tq.cleanAlbum != nil ? ArtworkText.confidence(query: tq, candidateArtist: cand.subtitle, candidateName: cand.title, albumLookup: true) : 0
                let titleHit = ArtworkText.confidence(query: tq, candidateArtist: cand.subtitle, candidateName: cand.title, albumLookup: false)
                let bonus = 0.04 * max(albumHit, titleHit)
                cand.confidence = min(1.0, cand.confidence + bonus)
            }
            if let cur = byURL[cand.url] {
                let curBand = Int((cur.confidence * 20).rounded())
                let newBand = Int((cand.confidence * 20).rounded())
                if newBand > curBand || (newBand == curBand && (rank[cand.source] ?? 99) < (rank[cur.source] ?? 99)) {
                    byURL[cand.url] = cand
                }
            } else {
                byURL[cand.url] = cand
            }
        }
        return byURL.values.sorted { a, b in
            let ba = Int((a.confidence * 20).rounded())
            let bb = Int((b.confidence * 20).rounded())
            if ba != bb { return ba > bb }
            let ra = rank[a.source] ?? 99
            let rb = rank[b.source] ?? 99
            if ra != rb { return ra < rb }
            if a.confidence != b.confidence { return a.confidence > b.confidence }
            return a.url < b.url
        }
    }

    /// The provider walk (internal for tests).
    func walk(_ q: ArtworkQuery, key: String, list: [ArtworkSourcePref], signature: String) async -> String? {
        var failed = false
        for id in ArtworkSources.walk(list) {
            if Task.isCancelled { return nil }
            if id == .youtube { break }
            guard let p = providers[id] else { continue }
            do {
                if let m = try await p.find(q), m.confidence >= minimum {
                    store.store(key, match: m, source: id, signature: signature)
                    return m.url
                }
            } catch is CancellationError {
                return nil
            } catch {
                if case YTPError.cancelled = error { return nil }
                failed = true
            }
        }
        // A transport failure may be temporary: remember the miss only when every provider answered.
        if !failed, !Task.isCancelled { store.store(key, match: nil, source: nil, signature: signature) }
        return nil
    }
}

/// At most `limit` lookups at once; high-priority lookups jump ahead of low-priority ones, and cancelled waiters
/// drop out immediately without consuming a slot.
actor ArtworkSlots {
    private struct Waiter {
        let id: UInt64
        let priority: ArtworkPriority
        let cont: CheckedContinuation<Bool, Never>
    }
    private let limit: Int
    private var active = 0
    private var nextId: UInt64 = 0
    private var waiting: [Waiter] = []
    init(limit: Int) { self.limit = limit }
    var waitingCount: Int { waiting.count }

    func run<T: Sendable>(priority: ArtworkPriority = .low, _ body: @Sendable () async -> T?) async -> T? {
        if Task.isCancelled { return nil }
        let acquired: Bool
        if active < limit {
            active += 1
            acquired = true
        } else {
            nextId &+= 1
            let id = nextId
            acquired = await withTaskCancellationHandler {
                await withCheckedContinuation { cont in
                    if Task.isCancelled {
                        cont.resume(returning: false)
                        return
                    }
                    let w = Waiter(id: id, priority: priority, cont: cont)
                    if priority == .high, let idx = waiting.firstIndex(where: { $0.priority < .high }) {
                        waiting.insert(w, at: idx)
                    } else {
                        waiting.append(w)
                    }
                }
            } onCancel: {
                Task { await self.cancelWaiter(id) }
            }
        }
        guard acquired else { return nil }
        defer { release() }
        if Task.isCancelled { return nil }
        return await body()
    }

    private func cancelWaiter(_ id: UInt64) {
        if let idx = waiting.firstIndex(where: { $0.id == id }) {
            waiting.remove(at: idx).cont.resume(returning: false)
        }
    }

    private func release() {
        if waiting.isEmpty {
            active -= 1
        } else {
            waiting.removeFirst().cont.resume(returning: true)
        }
    }
}

/// Remembers a recent Plex artwork failure so an unreachable server doesn't delay every card/row artwork walk.
private final class PlexArtworkBackoff: @unchecked Sendable {
    private let lock = NSLock()
    private var skipUntil = Date.distantPast
    private let cooldown: TimeInterval
    init(cooldown: TimeInterval = 60) { self.cooldown = cooldown }
    func isCoolingDown(now: Date = Date()) -> Bool { lock.withLock { now < skipUntil } }
    func markFailed(now: Date = Date()) { lock.withLock { skipUntil = now.addingTimeInterval(cooldown) } }
    func markSucceeded() { lock.withLock { skipUntil = .distantPast } }
}

extension ArtworkService {
    /// The production wiring: Plex, iTunes, Deezer, MusicBrainz + Cover Art Archive, Last.fm.
    /// Uses a dedicated `artworkHTTP` transport when given so artwork lookups never contend with playback HTTP.
    static func standard(settings: any KeyValueStore, db: SQLiteDatabase, http: any HTTPTransport,
                         artworkHTTP: (any HTTPTransport)? = nil, clock: any Clock,
                         plex: PlexClient, lastfm: LastFmClient, changes: ChangeBroadcaster? = nil) -> ArtworkService {
        let artHTTP = artworkHTTP ?? http
        let plexBackoff = PlexArtworkBackoff()
        let plexProvider = PlexArtworkProvider(lookup: { q in
            guard plex.isConfigured() else { return nil }
            if plexBackoff.isCoolingDown(now: clock.now()) { throw YTPError.network("Plex artwork temporarily skipped") }
            let want = Track(videoId: "", title: q.title, artist: q.artist, album: q.album, duration: q.duration)
            do {
                let hit = try await plex.artworkSearch(want, via: artHTTP, timeout: 2.5)
                plexBackoff.markSucceeded()
                return hit
            } catch {
                if YTPError.wrap(error) != .cancelled { plexBackoff.markFailed(now: clock.now()) }
                throw error
            }
        }, search: { query, limit in
            guard plex.isConfigured() else { return [] }
            if plexBackoff.isCoolingDown(now: clock.now()) { return [] }
            do {
                let items = try await plex.rawSearch(query, limit: max(limit, 12), via: artHTTP, timeout: 3.0)
                plexBackoff.markSucceeded()
                var byURL: [String: ArtworkCandidate] = [:]
                for item in items {
                    guard let thumb = item.thumbnail, !thumb.isEmpty else { continue }
                    let title = item.album ?? item.title
                    let c = ArtworkText.searchRelevance(query: query, title: title, subtitle: item.artist, extraTitle: item.title)
                    let cand = ArtworkCandidate(url: thumb, source: .plex, title: title, subtitle: item.artist, confidence: c)
                    if let cur = byURL[thumb], cur.confidence >= c { continue }
                    byURL[thumb] = cand
                }
                return byURL.values.sorted { $0.confidence > $1.confidence }.prefix(limit).map { $0 }
            } catch {
                if YTPError.wrap(error) != .cancelled { plexBackoff.markFailed(now: clock.now()) }
                throw error
            }
        })
        let lastProvider = LastFmArtworkProvider(call: { method, params in
            do { return try await lastfm.call(method, params, signed: false, withSession: false) } catch {
                if "\(error)".contains(" error 6 ") { return nil }   // "not found"
                throw error
            }
        }, configured: { lastfm.hasKeys })
        return ArtworkService(settings: settings, store: ArtworkStore(db: db, clock: clock),
                              providers: [plexProvider, ITunesArtworkProvider(http: artHTTP), DeezerArtworkProvider(http: artHTTP),
                                          CoverArtArchiveProvider(http: artHTTP), lastProvider],
                              changes: changes)
    }
}
