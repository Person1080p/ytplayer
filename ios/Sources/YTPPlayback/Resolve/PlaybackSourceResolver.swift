import Foundation
import YTPCore

/// What the engine should load for a queue item.
public enum PlayableSource: Hashable, Sendable {
    /// A fresh cached m4a (source `cache`).
    case cachedFile(URL, kbps: Int?)
    /// A music-folder file (source `local`).
    case localFile(URL, item: LibraryItem)
    /// Plex / Jellyfin URL.
    case library(LibraryStream, item: LibraryItem)
    /// YouTube stream (played through the caching resource loader).
    case youtube(ResolvedAudio)

    public var audioSource: AudioSource {
        switch self {
        case .cachedFile: return .cache
        case .localFile: return .local
        case .library(_, let item): return item.source.audioSource
        case .youtube: return .youtube
        }
    }

    /// Stream bitrate for the badge and the stall feedback (nil when unknown).
    public var kbps: Int? {
        switch self {
        case .cachedFile(_, let kbps): return kbps
        case .localFile: return nil
        case .library(let stream, _): return stream.kbps
        case .youtube(let r): return r.kbps
        }
    }

    public var isLive: Bool {
        if case .youtube(let r) = self { return r.isLive }
        return false
    }

    /// Whether the whole file is local (fully "buffered" for the seek bar and the preload trigger).
    public var isLocal: Bool {
        switch self {
        case .cachedFile, .localFile: return true
        case .library, .youtube: return false
        }
    }
}

/// Per-load options of the source walk.
public struct SourceWalkOptions: Hashable, Sendable {
    /// Recovery options for the YouTube resolver.
    public var resolve: ResolveOptions
    /// A music-folder file failed to play this session: the next source plays it (`skipLocal`).
    public var skipLocal: Bool
    /// The cached copy failed to play: go to YouTube itself.
    public var skipCache: Bool
    /// Sources whose copy of this song failed to play this session (a Plex/Jellyfin item that failed or never
    /// started, an unreadable folder file): the walk goes on to the next source instead of trying them again.
    public var skipSources: Set<SourceId>

    public init(resolve: ResolveOptions = .default, skipLocal: Bool = false, skipCache: Bool = false, skipSources: Set<SourceId> = []) {
        self.resolve = resolve; self.skipLocal = skipLocal; self.skipCache = skipCache; self.skipSources = skipSources
    }
    public static let `default` = SourceWalkOptions()
}

/// Walks `SourcePlanning.plan` for a track (spec-server 8.3 + spec-playback 3.1.2/4.2): own library first,
/// libraries by priority, music folder, then the cache and YouTube at the `youtube` position;
/// marks/clears missing and builds the not-found / rate-limited messages.
public final class PlaybackSourceResolver: Sendable {
    let planner: any SourcePlanning
    let libraries: [any LibrarySource]
    let folder: any FolderAccess
    let cache: AudioCacheStore
    let youtube: any YouTubeStreamResolver
    let deferred: any DeferredResolving
    let missing: any MissingAudioStore
    /// A Plex/Jellyfin leg (lookup + stream URL) that takes longer than this counts as "can't play it right now" and
    /// the walk moves on (an unreachable server away from home must not hold every song's load past its timeout).
    let libraryLegTimeout: Double
    /// Shorter timeout for a remote library leg when a local copy (music folder or fresh audio cache) is already ready
    /// on disk later in the plan, so an unreachable/slow LAN server never stalls local playback.
    let localFallbackTimeout: Double
    /// Timeout for a remote library leg when another fallback source (e.g. YouTube) follows it.
    let fallbackRemoteTimeout: Double
    /// Base cooldown for a remote library (Plex/Jellyfin) that just failed or timed out; consecutive timeouts while
    /// away from home escalate (1× → 5× → 15×) and reset immediately on network change or any successful lookup.
    let remoteCooldown: Double
    let clock: any Clock
    private let reachability = RemoteReachability()

    public init(planner: any SourcePlanning, libraries: [any LibrarySource], folder: any FolderAccess, cache: AudioCacheStore,
                youtube: any YouTubeStreamResolver, deferred: any DeferredResolving, missing: any MissingAudioStore,
                libraryLegTimeout: Double = 8, localFallbackTimeout: Double = 2.5, fallbackRemoteTimeout: Double = 4,
                remoteCooldown: Double = 60, clock: any Clock = SystemClock()) {
        self.planner = planner; self.libraries = libraries; self.folder = folder; self.cache = cache
        self.youtube = youtube; self.deferred = deferred; self.missing = missing
        self.libraryLegTimeout = libraryLegTimeout
        self.localFallbackTimeout = localFallbackTimeout
        self.fallbackRemoteTimeout = fallbackRemoteTimeout
        self.remoteCooldown = remoteCooldown
        self.clock = clock
    }

    /// Marks a remote library (Plex/Jellyfin) temporarily unreachable (e.g., its stream never produced audio), so
    /// subsequent songs with a fallback source don't each wait out another timeout.
    public func markUnreachable(_ source: SourceId) {
        guard source == .plex || source == .jellyfin, remoteCooldown > 0 else { return }
        _ = reachability.markUnreachable(source, now: clock.now(), baseCooldown: remoteCooldown)
    }

    /// Clears unreachable backoff (network changed, source settings changed, or explicit reload).
    public func clearUnreachable(_ source: SourceId? = nil) {
        reachability.clear(source)
    }

    public static let noSourceMessage = "No audio source is on. Turn one on in Settings → Audio sources."
    public static let pickCopySuffix = ". Pick a copy with ⋯ → Change audio source."

    enum Tried: Sendable {
        case played(PlayableSource)
        case notThere
        case failed(YTPError)
        case timedOut
    }

    public func resolve(_ track: Track, budgetKbps: Int?, options: ResolveOptions = .default) async throws -> PlayableSource {
        try await resolve(track, budgetKbps: budgetKbps, walk: SourceWalkOptions(resolve: options))
    }

    public func resolve(_ track: Track, budgetKbps: Int?, walk: SourceWalkOptions) async throws -> PlayableSource {
        let id = track.videoId
        let plan = await planner.plan(for: id)
        // If a remote library (Plex/Jellyfin) sits ahead of a local source (music folder or YouTube audio cache),
        // pre-check local availability concurrently so we know in milliseconds whether a local copy is ready and
        // can cap the remote wait to `localFallbackTimeout` (and reuse the result without duplicating work).
        let firstRemoteIdx = plan.firstIndex { ($0 == .plex || $0 == .jellyfin) && !walk.skipSources.contains($0) }
        var precheckedLocal: Tried?
        var precheckedCache: PlayableSource?
        let hasLocalAfterRemote: Bool = {
            guard let rIdx = firstRemoteIdx else { return false }
            return plan[(rIdx + 1)...].contains {
                ($0 == .local && !walk.skipLocal && !walk.skipSources.contains(.local))
                    || ($0 == .youtube && !walk.skipCache && !walk.skipSources.contains(.youtube))
            }
        }()
        if hasLocalAfterRemote {
            let checkFolder = plan.contains(.local) && !walk.skipLocal && !walk.skipSources.contains(.local)
            let checkCache = plan.contains(.youtube) && !walk.skipCache && !walk.skipSources.contains(.youtube)
            async let localAttempt: Tried? = checkFolder ? libraryLeg(.local, track: track, budgetKbps: budgetKbps) : nil
            async let cacheAttempt: PlayableSource? = checkCache ? fastCachedFile(for: id, budgetKbps: budgetKbps) : nil
            precheckedLocal = await localAttempt
            precheckedCache = await cacheAttempt
        }
        let hasReadyLocal: Bool = {
            if case .played = precheckedLocal { return true }
            return precheckedCache != nil
        }()

        var failure: YTPError?
        for (idx, source) in plan.enumerated() {
            try Task.checkCancellation()
            if walk.skipSources.contains(source) {
                // Skipped (its copy failed this session): a failure, never "not found" (the song isn't marked missing,
                // and a song only in that library says it can't play right now).
                if failure == nil { failure = unavailable(source, id: id) }
                continue
            }
            let tried: Tried
            switch source {
            case .youtube:
                if let cached = precheckedCache {
                    tried = .played(cached)
                } else {
                    tried = await youtubeLeg(track, budgetKbps: budgetKbps, walk: walk)
                }
            case .local:
                if walk.skipLocal { continue }
                if let local = precheckedLocal {
                    tried = local
                } else {
                    tried = await libraryLeg(source, track: track, budgetKbps: budgetKbps)
                }
            case .plex, .jellyfin:
                let hasFallbackAfter = plan[(idx + 1)...].contains { !walk.skipSources.contains($0) && !($0 == .local && walk.skipLocal) }
                if hasFallbackAfter && reachability.isUnreachable(source, now: clock.now()) {
                    tried = .failed(unavailable(source, id: id))
                } else {
                    let timeout: Double
                    if hasReadyLocal {
                        timeout = min(libraryLegTimeout, localFallbackTimeout)
                    } else if hasFallbackAfter {
                        timeout = min(libraryLegTimeout, fallbackRemoteTimeout)
                    } else {
                        timeout = libraryLegTimeout
                    }
                    let raced = await Self.race(seconds: timeout, timedOut: Tried.timedOut) { [self] in
                        await self.libraryLeg(source, track: track, budgetKbps: budgetKbps)
                    }
                    switch raced {
                    case .timedOut:
                        let wait = remoteCooldown > 0 ? reachability.markUnreachable(source, now: clock.now(), baseCooldown: remoteCooldown) : 0
                        PlaybackDiagnostics.shared.record("source", "\(source.rawValue) lookup timed out (\(String(format: "%.1f", timeout)) s); cooling down \(Int(wait)) s")
                        tried = .failed(unavailable(source, id: id))
                    case .failed(let e):
                        if !(e == .cancelled && Task.isCancelled) { markUnreachable(source) }
                        tried = .failed(e)
                    case .played, .notThere:
                        reachability.clear(source)
                        tried = raced
                    }
                }
            }
            switch tried {
            case .played(let s):
                missing.clear(id)
                return s
            case .notThere:
                continue
            case .failed(let e):
                // Only a real cancellation (a newer load replaced this one) ends the walk. A `.cancelled` that bubbled
                // up from a transport while this task is still wanted is a failure of that leg: swallowing it left the
                // engine waiting for a load that would never report back.
                if e == .cancelled && Task.isCancelled { throw e }
                failure = e == .cancelled ? .unavailable("The audio source stopped answering") : e
            case .timedOut:
                failure = unavailable(source, id: id)
            }
        }
        try Task.checkCancellation()
        if let failure { throw failure }
        let msg = planner.notFoundMessage(tried: plan)
        if plan.isEmpty { throw YTPError.notConfigured(msg.isEmpty ? Self.noSourceMessage : msg) }
        missing.mark(id, reason: msg)
        throw YTPError.notFound(msg + Self.pickCopySuffix)
    }

    /// Checks only the on-device audio cache (zero network calls) for a known YouTube video id.
    private func fastCachedFile(for videoId: String, budgetKbps: Int?) async -> PlayableSource? {
        guard !MediaID.isLibraryOnlyId(videoId), !MediaID.isDeferredId(videoId) else { return nil }
        guard let video = try? await deferred.youtubeVideoID(for: videoId),
              let file = await cache.freshFile(for: video, budgetKbps: budgetKbps) else { return nil }
        return .cachedFile(file, kbps: 130)
    }

    func libraryLeg(_ source: SourceId, track: Track, budgetKbps: Int?) async -> Tried {
        guard let lib = libraries.first(where: { $0.id.sourceId == source }) else { return .notThere }
        let item: LibraryItem?
        do {
            item = try await lib.findItem(for: track)
        } catch {
            if YTPError.wrap(error) == .cancelled && Task.isCancelled { return .failed(.cancelled) }
            Log.warn("\(source.rawValue) lookup failed for \(track.videoId): \(error)")
            return .failed(unavailable(source, id: track.videoId))
        }
        guard let item else { return .notThere }
        if item.source == .local {
            guard let root = await folder.rootURL(), let rel = item.relativePath else { return .notThere }
            let url = root.appendingPathComponent(rel)
            if let problem = Self.folderFileProblem(url) {
                // Not readable now (an iCloud placeholder, a provider file that is locked by data protection while the
                // phone is locked, a file that went away): the next source plays it, never a dead item at the boundary.
                PlaybackDiagnostics.shared.record("folder", "\(track.videoId) \(url.lastPathComponent): \(problem); next source")
                Log.warn("folder file unreadable for \(track.videoId): \(problem)")
                return .failed(unavailable(source, id: track.videoId))
            }
            return .played(.localFile(url, item: item))
        }
        do {
            let stream = try await lib.stream(for: item, budgetKbps: budgetKbps)
            return .played(.library(stream, item: item))
        } catch {
            if YTPError.wrap(error) == .cancelled && Task.isCancelled { return .failed(.cancelled) }
            Log.warn("\(source.rawValue) stream failed for \(track.videoId): \(error)")
            return .failed(unavailable(source, id: track.videoId))
        }
    }

    /// Why a music-folder file can't be played right now (nil: it opens and its first bytes read). Opening and reading
    /// is the real test: `fileExists`/`isReadableFile` say yes for a file whose data protection class keeps it locked
    /// while the phone is locked, or for a provider file whose extension can't run in the background. An evicted iCloud
    /// file (only `.<name>.icloud` is there) is asked to download for next time.
    public static func folderFileProblem(_ url: URL) -> String? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else {
            let placeholder = url.deletingLastPathComponent().appendingPathComponent("." + url.lastPathComponent + ".icloud")
            if fm.fileExists(atPath: placeholder.path) {
                #if os(iOS) || os(macOS)
                try? fm.startDownloadingUbiquitousItem(at: url)
                #endif
                return "an iCloud placeholder (not downloaded; asked to download)"
            }
            return "file not found"
        }
        do {
            let h = try FileHandle(forReadingFrom: url)
            defer { try? h.close() }
            guard let d = try h.read(upToCount: 4), !d.isEmpty else { return "empty file" }
            return nil
        } catch {
            let ns = error as NSError
            let under = (ns.userInfo[NSUnderlyingErrorKey] as? NSError).map { " (\($0.domain) \($0.code))" } ?? ""
            return "can't be read: \(ns.domain) \(ns.code)\(under)"
        }
    }

    /// Runs `body`, but answers `timedOut` if it takes longer than `seconds` (the body is cancelled and left to finish
    /// on its own: a hung, cancellation-deaf request can't hold the caller).
    static func race<T: Sendable>(seconds: Double, timedOut: T, _ body: @escaping @Sendable () async -> T) async -> T {
        let gate = RaceGate<T>()
        let work = Task { gate.finish(await body()) }
        let timer = Task {
            try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
            gate.finish(timedOut)
        }
        let result = await withTaskCancellationHandler {
            await gate.value()
        } onCancel: {
            work.cancel()
            gate.finish(timedOut)
        }
        work.cancel()
        timer.cancel()
        return result
    }

    /// A library has (or may have) the song but can't play it now.
    func unavailable(_ source: SourceId, id: String) -> YTPError {
        let label = source.notFoundLabel
        if MediaID.ownLibrary(id)?.sourceId == source {
            return .notConfigured("This song is only in \(label), which can't play it right now")
        }
        return .notConfigured("\(label.prefix(1).uppercased() + label.dropFirst()) can't play this song right now")
    }

    func youtubeLeg(_ track: Track, budgetKbps: Int?, walk: SourceWalkOptions) async -> Tried {
        let video: String?
        do {
            video = try await deferred.youtubeVideoID(for: track.videoId)
        } catch {
            return .failed(YTPError.wrap(error))
        }
        guard let video else { return .notThere }
        if !walk.skipCache, let file = await cache.freshFile(for: video, budgetKbps: budgetKbps) {
            return .played(.cachedFile(file, kbps: 130))
        }
        do {
            let r = try await youtube.resolve(videoId: video, level: AudioLevel.forBudget(budgetKbps), options: walk.resolve)
            return .played(.youtube(r))
        } catch {
            let e = YTPError.wrap(error)
            if case .videoGone(let m) = e { missing.mark(track.videoId, reason: m) }
            return .failed(e)
        }
    }

    /// Recovery / expired URL: drop the cached resolution and resolve again (optionally starting after a client).
    public func reresolveYouTube(videoId: String, level: AudioLevel, startAfter: InnerTubeClientKind? = nil) async throws -> ResolvedAudio {
        await youtube.invalidate(videoId: videoId)
        return try await youtube.resolve(videoId: videoId, level: level,
                                         options: ResolveOptions(startAfter: startAfter, bypassCache: true))
    }

    /// Source change (audio source sheet): forget cached resolutions for the song.
    public func invalidate(videoId: String) async {
        await youtube.invalidate(videoId: videoId)
        if let v = try? await deferred.youtubeVideoID(for: videoId), v != videoId { await youtube.invalidate(videoId: v) }
    }
}

/// One-shot result slot for `PlaybackSourceResolver.race`: the first `finish` wins, the waiter resumes exactly once.
final class RaceGate<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: T?
    private var waiter: CheckedContinuation<T, Never>?

    func finish(_ value: T) {
        let resume: CheckedContinuation<T, Never>? = lock.withLock {
            guard result == nil else { return nil }
            result = value
            let w = waiter
            waiter = nil
            return w
        }
        resume?.resume(returning: value)
    }

    func value() async -> T {
        await withCheckedContinuation { (c: CheckedContinuation<T, Never>) in
            let ready: T? = lock.withLock {
                if let r = result { return r }
                waiter = c
                return nil
            }
            if let ready { c.resume(returning: ready) }
        }
    }
}

/// Remembers recently unreachable remote libraries (Plex / Jellyfin) so consecutive songs don't each wait out a timeout.
/// Escalates consecutive failures (1× → 5× → 15× base cooldown) while away from home; resets on success or network change.
private final class RemoteReachability: @unchecked Sendable {
    private let lock = NSLock()
    private var skipUntil: [SourceId: Date] = [:]
    private var strikes: [SourceId: Int] = [:]

    func isUnreachable(_ source: SourceId, now: Date) -> Bool {
        lock.withLock {
            guard let until = skipUntil[source] else { return false }
            if now < until { return true }
            skipUntil[source] = nil
            return false
        }
    }

    @discardableResult
    func markUnreachable(_ source: SourceId, now: Date, baseCooldown: Double) -> Double {
        lock.withLock {
            let n = (strikes[source] ?? 0) + 1
            strikes[source] = n
            let multiplier: Double = n == 1 ? 1 : (n == 2 ? 5 : 15)
            let wait = baseCooldown * multiplier
            skipUntil[source] = now.addingTimeInterval(wait)
            return wait
        }
    }

    func clear(_ source: SourceId? = nil) {
        lock.withLock {
            if let source {
                skipUntil[source] = nil
                strikes[source] = nil
            } else {
                skipUntil.removeAll()
                strikes.removeAll()
            }
        }
    }
}
