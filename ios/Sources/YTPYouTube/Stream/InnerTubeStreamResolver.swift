import Foundation
import YTPCore

/// `YouTubeStreamResolver`: `/player` with the client ladder (see `PlayerClient`), `FormatPicker`, playability
/// classification, resolve cache (`videoId|level|client`, single-flight), global rate gate (spec-playback 3.2).
///
/// Ladder rules:
/// - Clients run one after another, never in parallel; the last client that worked (`ytmusic.resolver_client`)
///   goes first; `startAfter` (recovery step 1) starts after that client.
/// - Every request carries a visitor id (`ytmusic.resolver_visitor`). Without one, VISIONOS/ANDROID_VR answer
///   "Sign in to confirm you're not a bot" for most videos; the id from that very answer clears it (tested
///   2026-11-30), so a bot check sent without a visitor is retried once with the id YouTube just assigned.
/// - A bot check moves on to the next client; only when every client bot-checks is it treated as rate limiting.
///   HTTP 429 / "try again later" stops the ladder at once and trips the rate gate.
/// - A client flagged with `probeOffset` (ANDROID_VR) must serve one byte past its PO-token wall first.
/// - Video gone stops the ladder (every client would answer the same).
/// - Cookies are never sent. Age-gated videos fail with `.loginRequired` (signed-in resolution would need a web/TV
///   client and its JS player, which isn't implemented).
public final class InnerTubeStreamResolver: YouTubeStreamResolver, Sendable {
    /// Visitor id used by the resolver's anonymous clients (A's own `ytmusic.*` key).
    public static let visitorKey = "ytmusic.resolver_visitor"

    let http: any HTTPTransport
    let settings: any KeyValueStore
    let clock: any Clock
    let random: any RandomSource
    let cache: ResolveCache
    public let gate: RateGate
    let log: YouTubeRequestLog?
    let ladder: [PlayerClient]

    public init(http: any HTTPTransport, settings: any KeyValueStore, clock: any Clock, random: any RandomSource,
                log: YouTubeRequestLog? = nil, ladder: [PlayerClient] = PlayerClient.ladder) {
        self.http = http
        self.settings = settings
        self.clock = clock
        self.random = random
        self.cache = ResolveCache(clock: clock)
        self.gate = RateGate(clock: clock)
        self.log = log
        self.ladder = ladder
    }

    public func resolve(videoId: String, level: AudioLevel, options: ResolveOptions) async throws -> ResolvedAudio {
        guard MediaID.isYouTubeId(videoId) else { throw YTPError.badRequest("not a YouTube video id: \(videoId)") }
        try await gate.check()
        let order = clientOrder(startAfter: options.startAfter)
        guard let first = order.first else { throw YTPError.unavailable("No YouTube client left to try") }
        let key = "\(videoId)|\(level.rawValue)|\(first.kind.rawValue)"
        if !options.bypassCache, let hit = await cache.get(key) { return hit }
        let resolved = try await cache.flight(key) { [self] in
            try await runLadder(videoId: videoId, level: level, order: order)
        }
        await cache.put(key, resolved)
        return resolved
    }

    public func invalidate(videoId: String) async {
        await cache.invalidate(videoId: videoId)
    }

    // MARK: Ladder

    func clientOrder(startAfter: InnerTubeClientKind?) -> [PlayerClient] {
        var order = ladder
        if let last = settings.string(SettingsKey.ytResolverLastClient).flatMap(InnerTubeClientKind.init(rawValue:)),
           let i = order.firstIndex(where: { $0.kind == last }) {
            order.insert(order.remove(at: i), at: 0)
        }
        if let after = startAfter, let i = order.firstIndex(where: { $0.kind == after }) {
            order = Array(order[(i + 1)...]) + Array(order[..<i])
        }
        return order
    }

    func runLadder(videoId: String, level: AudioLevel, order: [PlayerClient]) async throws -> ResolvedAudio {
        let budget: Int? = level == .high ? nil : level == .medium ? 96 : 48
        let allowHEAAC = settings.bool(SettingsKey.deviceAllowHEAAC) ?? false
        var lastError: YTPError?
        var botChecks = 0
        for client in order {
            try Task.checkCancellation()
            let v: JSONValue
            do {
                v = try await player(client, videoId: videoId)
            } catch let e as YTPError {
                switch e {
                case .rateLimited:
                    await gate.tripped()
                    throw YTPError.rateLimited(PlayabilityClassifier.rateLimitedMessage)
                case .network, .cancelled:
                    throw e
                default:
                    lastError = e
                    continue
                }
            }
            switch PlayabilityClassifier.classify(v) {
            case .ok:
                if let live = try await liveResult(v, client: client, videoId: videoId, level: level, allowHEAAC: allowHEAAC) {
                    await gate.succeeded()
                    return live
                }
                let formats = (v.at("streamingData", "adaptiveFormats")?.arrayValue ?? [])
                    + (v.at("streamingData", "formats")?.arrayValue ?? [])
                guard let f = FormatPicker.pick(formats.compactMap(StreamFormat.init(json:)), budgetKbps: budget, allowHEAAC: allowHEAAC),
                      let resolved = Self.resolved(v, format: f, client: client, videoId: videoId, now: clock.now()) else {
                    lastError = .unavailable("YouTube returned no playable AAC audio for this song")
                    continue
                }
                if let offset = client.probeOffset, let total = f.contentLength, total > offset,
                   !(try await urlServes(resolved, at: offset)) {
                    lastError = .urlRejected("YouTube refused this song's audio file (\(client.clientName))")
                    continue
                }
                settings.set(SettingsKey.ytResolverLastClient, client.kind.rawValue)
                await gate.succeeded()
                return resolved
            case .videoGone(let reason):
                Log.info("video gone \(videoId): \(reason)")
                throw YTPError.videoGone(PlayabilityClassifier.videoGoneMessage)
            case .rateLimited:
                await gate.tripped()
                throw YTPError.rateLimited(PlayabilityClassifier.rateLimitedMessage)
            case .botCheck:
                botChecks += 1
                lastError = .rateLimited(PlayabilityClassifier.rateLimitedMessage)
            case .loginRequired:
                lastError = .loginRequired(PlayabilityClassifier.ageRestrictedMessage)
            case .notLive(let reason):
                throw YTPError.unavailable(reason.isEmpty ? "This livestream isn't live right now" : reason)
            case .unplayable(let reason):
                lastError = .unavailable(reason.isEmpty ? "YouTube can't play this song right now" : reason)
            }
        }
        if botChecks == order.count && botChecks > 0 { await gate.tripped() }
        throw lastError ?? YTPError.unavailable("YouTube can't play this song right now")
    }

    /// One `/player` call with the visitor rules above; one 1 s retry on a network error.
    func player(_ client: PlayerClient, videoId: String) async throws -> JSONValue {
        let stored = settings.string(Self.visitorKey)
        var v = try await send(client, videoId: videoId, visitor: stored)
        let assigned = v.at("responseContext", "visitorData")?.stringValue
        if case .botCheck = PlayabilityClassifier.classify(v) {
            if stored == nil, let assigned {
                settings.set(Self.visitorKey, assigned)
                v = try await send(client, videoId: videoId, visitor: assigned)
            }
        } else if stored == nil, let assigned {
            settings.set(Self.visitorKey, assigned)
        }
        return v
    }

    private func send(_ client: PlayerClient, videoId: String, visitor: String?) async throws -> JSONValue {
        guard let request = client.playerRequest(videoId: videoId, visitorData: visitor) else {
            throw YTPError.badRequest("invalid player request")
        }
        var attempt = 0
        while true {
            attempt += 1
            let started = clock.now()
            do {
                let resp = try await http.send(request)
                let ms = Int(clock.now().timeIntervalSince(started) * 1000)
                if resp.status == 429 || (resp.status == 403 && resp.text.contains("Sorry")) {
                    record(client, videoId, "rate-limited", resp.status, ms, attempt)
                    throw YTPError.rateLimited(PlayabilityClassifier.rateLimitedMessage)
                }
                guard resp.isSuccess else {
                    record(client, videoId, "http-error", resp.status, ms, attempt)
                    throw YTPError.http(status: resp.status, message: "YouTube \(client.clientName) player failed: \(resp.status)")
                }
                let v = try JSONValue.parse(resp.body)
                record(client, videoId, v.at("playabilityStatus", "status")?.stringValue ?? "ok", resp.status, ms, attempt)
                return v
            } catch let e as YTPError {
                guard case .network = e, attempt < 2 else { throw e }
                record(client, videoId, "network-error", nil, 0, attempt)
                try await clock.sleep(seconds: 1)
            }
        }
    }

    /// One-byte ranged GET: false on 403/410 (PO token needed); other failures count as serving.
    func urlServes(_ r: ResolvedAudio, at offset: Int64) async throws -> Bool {
        var headers = r.headers
        headers["Range"] = "bytes=\(offset)-\(offset)"
        headers["Accept-Encoding"] = "identity"
        do {
            let resp = try await http.send(HTTPRequest(url: r.url, headers: headers, timeout: 15))
            return resp.status != 403 && resp.status != 410
        } catch let e as YTPError {
            if e == .cancelled { throw e }
            return true
        }
    }

    private func record(_ client: PlayerClient, _ videoId: String, _ outcome: String, _ status: Int?, _ ms: Int, _ attempt: Int) {
        log?.record(kind: "player", endpoint: client.clientName, detail: videoId, outcome: outcome, status: status, ms: ms,
                    attempt: attempt, error: nil, at: clock.unixNow())
    }

    // MARK: Results

    static func details(_ v: JSONValue) -> (title: String?, artist: String?, thumbnail: String?, length: Double?) {
        let d = v["videoDetails"]
        var author = d?["author"]?.stringValue
        while author?.hasSuffix(" - Topic") == true { author?.removeLast(" - Topic".count) }
        return (d?["title"]?.stringValue, author, JSONWalk.lastThumbnail(d?["thumbnail"]),
                d?["lengthSeconds"]?.doubleValue)
    }

    /// `expire=` (unix s) of a googlevideo URL minus 5 min; fallback now + 4 h.
    public static func expiry(of url: URL, now: Date) -> Date {
        if let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
           let e = items.first(where: { $0.name == "expire" })?.value.flatMap(Double.init) {
            return Date(timeIntervalSince1970: e - 300)
        }
        // Some URLs carry it as a path segment (`/expire/<ts>/`).
        let parts = url.path.split(separator: "/")
        if let i = parts.firstIndex(of: "expire"), i + 1 < parts.count, let e = Double(parts[i + 1]) {
            return Date(timeIntervalSince1970: e - 300)
        }
        return now.addingTimeInterval(4 * 3600)
    }

    static func resolved(_ v: JSONValue, format f: StreamFormat, client: PlayerClient, videoId: String, now: Date) -> ResolvedAudio? {
        guard let s = f.url, let url = URL(string: s) else { return nil }
        let d = details(v)
        let duration = f.approxDurationMs.map { Double($0) / 1000 } ?? d.length
        return ResolvedAudio(videoId: videoId, url: url, itag: f.itag, mime: f.mimeType, kbps: f.kbps,
                             contentLength: f.contentLength, durationSeconds: duration, headers: client.cdnHeaders,
                             expiresAt: expiry(of: url, now: now), client: client.kind, isLive: false, hlsManifestURL: nil,
                             title: d.title, artist: d.artist, album: nil, thumbnail: d.thumbnail,
                             initRange: f.initRange, indexRange: f.indexRange, loudnessDb: f.loudnessDb)
    }

    /// Livestreams play the HLS manifest (AVPlayer plays it directly). If the current client omitted `hlsManifestUrl`,
    /// try the remaining HLS-capable clients in order. When YouTube returns a master variant playlist, prefer its
    /// audio-only media playlist (itag 234 AAC-LC / 233 HE-AAC) so playback doesn't pull video bandwidth.
    func liveResult(_ v: JSONValue, client: PlayerClient, videoId: String, level: AudioLevel = .high,
                    allowHEAAC: Bool = false) async throws -> ResolvedAudio? {
        guard v.at("videoDetails", "isLive")?.boolValue == true else { return nil }
        var response = v
        var used = client
        if response.at("streamingData", "hlsManifestUrl")?.stringValue == nil {
            let candidates: [PlayerClient] = [.iosProducer, .visionOS, .androidVR, .ios]
            for alt in candidates where alt.kind != client.kind {
                try Task.checkCancellation()
                guard let candidate = try? await player(alt, videoId: videoId) else { continue }
                if candidate.at("streamingData", "hlsManifestUrl")?.stringValue != nil {
                    response = candidate
                    used = alt
                    break
                }
            }
        }
        guard let s = response.at("streamingData", "hlsManifestUrl")?.stringValue, let masterURL = URL(string: s) else {
            throw YTPError.unavailable("YouTube didn't return this livestream's audio")
        }
        let preferLow = level != .high && allowHEAAC
        let picked = await resolveAudioHLSPlaylist(masterURL: masterURL, headers: used.cdnHeaders, preferLow: preferLow)
        let playURL = picked?.url ?? masterURL
        let d = Self.details(response)
        let expires = response.at("streamingData", "expiresInSeconds")?.doubleValue
            .map { clock.now().addingTimeInterval($0 - 300) } ?? Self.expiry(of: masterURL, now: clock.now())
        return ResolvedAudio(videoId: videoId, url: playURL, itag: picked?.itag ?? 0, mime: "application/vnd.apple.mpegurl",
                             kbps: picked?.kbps, headers: used.cdnHeaders,
                             expiresAt: expires, client: used.kind, isLive: true, hlsManifestURL: playURL,
                             title: d.title, artist: d.artist, thumbnail: d.thumbnail)
    }

    private func resolveAudioHLSPlaylist(masterURL: URL, headers: [String: String], preferLow: Bool) async -> (url: URL, itag: Int, kbps: Int)? {
        guard let resp = try? await http.send(HTTPRequest(url: masterURL, headers: headers, timeout: 10)),
              resp.isSuccess else { return nil }
        return Self.pickAudioHLSPlaylist(from: resp.text, preferLow: preferLow)
    }

    /// Extracts the audio-only HLS media playlist (`GROUP-ID="234"` 128k AAC-LC or `"233"` 48k HE-AAC) from a YouTube
    /// master `hls_variant` manifest. Returns nil if `manifest` isn't a master HLS playlist with separate audio media.
    public static func pickAudioHLSPlaylist(from manifest: String, preferLow: Bool = false) -> (url: URL, itag: Int, kbps: Int)? {
        guard manifest.hasPrefix("#EXTM3U") else { return nil }
        var byGroup: [String: URL] = [:]
        var fallback: URL?
        for rawLine in manifest.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("#EXT-X-MEDIA:"), line.contains("TYPE=AUDIO") else { continue }
            guard let uri = hlsAttribute("URI", in: line), let url = URL(string: uri) else { continue }
            if fallback == nil { fallback = url }
            if let group = hlsAttribute("GROUP-ID", in: line) {
                byGroup[group] = url
            }
        }
        let order: [(group: String, itag: Int, kbps: Int)] = preferLow
            ? [("233", 233, 48), ("234", 234, 128)]
            : [("234", 234, 128), ("233", 233, 48)]
        for entry in order {
            if let url = byGroup[entry.group] {
                return (url, entry.itag, entry.kbps)
            }
        }
        if let fallback { return (fallback, 0, 128) }
        return nil
    }

    private static func hlsAttribute(_ name: String, in line: String) -> String? {
        let needle = "\(name)=\""
        guard let range = line.range(of: needle) else { return nil }
        let rest = line[range.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return nil }
        return String(rest[..<end])
    }
}
