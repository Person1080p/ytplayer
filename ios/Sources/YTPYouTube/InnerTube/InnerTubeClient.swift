import Foundation
import YTPCore

/// Transport for `https://music.youtube.com/youtubei/v1/<endpoint>` (spec-server 2.1/2.2): WEB_REMIX context,
/// headers, credentials per profile (cookie + SAPISIDHASH / anonymous / fresh visitor), retries, `logged_in`
/// session tracking. Every request (and every plain GET: history ping, player script) takes a slot from the
/// global `YouTubeGovernor` first, which owns spacing, priorities and the cooldown. Identical requests in flight
/// at the same time (same endpoint, credentials and body) share one network call.
public actor InnerTubeClient {
    /// Single UA constant for every WEB_REMIX call (the server's; known to work).
    public static let userAgent = "Mozilla/5.0 (X11; Linux x86_64; rv:132.0) Gecko/20100101 Firefox/132.0"
    public static let origin = "https://music.youtube.com"
    static let base = "https://music.youtube.com/youtubei/v1/"

    /// Who a request is made as.
    public enum Creds: Sendable, Equatable {
        /// Signed in with the saved Google cookie header.
        case cookie(String)
        /// Fresh profile: anonymous visitor, nil until YouTube assigns an id.
        case visitor(String?)
        case anonymous

        var label: String {
            switch self {
            case .cookie: return "signed-in"
            case .visitor: return "fresh"
            case .anonymous: return "anon"
            }
        }

        /// Coalescing key part (never the cookie itself).
        var flightKey: String {
            switch self {
            case .cookie(let c): return "c:" + Digest.sha1Hex(c)
            case .visitor(let v): return "v:" + (v ?? "")
            case .anonymous: return "a"
            }
        }
    }

    enum SendError: Error {
        case rateLimited(YTPError)
        case retryable(YTPError)
        case fatal(YTPError)
    }

    /// One shared network call for identical concurrent requests.
    final class Flight: @unchecked Sendable {
        let task: Task<JSONValue, Error>
        let ticket: UInt64
        var joiners = 0
        var left = 0
        init(task: Task<JSONValue, Error>, ticket: UInt64) { self.task = task; self.ticket = ticket }
    }

    let http: any HTTPTransport
    let settings: any KeyValueStore
    let secrets: any SecretStore
    let clock: any Clock
    let random: any RandomSource
    let changes: ChangeBroadcaster
    public nonisolated let log: YouTubeRequestLog
    public nonisolated let governor: YouTubeGovernor

    private var flights: [String: Flight] = [:]
    /// Session tri-state of the saved sign-in: nil unknown, true signed in, false signed out.
    private var sessionLoggedIn: Bool?
    private var sts: (value: Int, at: Date)?

    public init(http: any HTTPTransport, settings: any KeyValueStore, secrets: any SecretStore,
                clock: any Clock, random: any RandomSource, changes: ChangeBroadcaster,
                log: YouTubeRequestLog? = nil, governor: YouTubeGovernor? = nil) {
        self.http = http
        self.settings = settings
        self.secrets = secrets
        self.clock = clock
        self.random = random
        self.changes = changes
        let log = log ?? YouTubeRequestLog(settings: settings)
        self.log = log
        self.governor = governor ?? YouTubeGovernor(clock: clock, random: random, settings: settings, log: log)
    }

    // MARK: Profile / credentials

    /// `main` or `fresh` (setting `profile.active`).
    public nonisolated var profile: ListenerProfile {
        settings.string(SettingsKey.profileActive) == ListenerProfile.fresh.rawValue ? .fresh : .main
    }

    /// The saved Google sign-in, whichever profile is active.
    public nonisolated func storedCookie() -> String? {
        guard let c = secrets.secret(SecretKey.ytmusicCookie), !c.isEmpty else { return nil }
        return c
    }

    /// A saved cookie with a SAPISID exists.
    public nonisolated func isAuthenticated() -> Bool {
        storedCookie().flatMap(SAPISIDHash.sapisid(fromCookieHeader:)) != nil
    }

    /// Requests are made as the signed-in account right now (main profile + SAPISID cookie).
    public nonisolated func signedInNow() -> Bool {
        profile == .main && isAuthenticated()
    }

    public nonisolated func activeCreds() -> Creds {
        if profile == .fresh { return .visitor(settings.string(SettingsKey.profileFreshVisitor)) }
        return storedCookie().map(Creds.cookie) ?? .anonymous
    }

    // MARK: Public post

    /// POSTs `body` with the active profile's credentials (the client sets `context`).
    /// The lane comes from `YouTubeGovernor.lane` / `RequestContext.priority`.
    public func post(_ endpoint: String, body: JSONValue) async throws -> JSONValue {
        try await post(endpoint, body: body, creds: activeCreds())
    }

    public func post(_ endpoint: String, body: JSONValue, creds: Creds) async throws -> JSONValue {
        let lane = YouTubeLane.current
        let key = "\(endpoint)|\(creds.flightKey)|\(String(decoding: body.encoded(), as: UTF8.self))"
        let flight: Flight
        if let f = flights[key] {
            flight = f
            await governor.promote(f.ticket, to: lane)
        } else {
            let ticket = governor.newTicket()
            let task = Task { try await self.send(endpoint, body: body, creds: creds, lane: lane, ticket: ticket) }
            flight = Flight(task: task, ticket: ticket)
            flights[key] = flight
            Task { _ = try? await task.value; self.landed(key, flight) }
        }
        flight.joiners += 1
        return try await withTaskCancellationHandler {
            try await flight.task.value
        } onCancel: {
            Task { await self.leave(flight) }
        }
    }

    private func landed(_ key: String, _ f: Flight) {
        if flights[key] === f { flights[key] = nil }
    }

    /// A caller gave up; the shared call is cancelled once every caller did.
    private func leave(_ f: Flight) {
        f.left += 1
        if f.left >= f.joiners { f.task.cancel() }
    }

    /// The request with its retries; each attempt takes a governor slot.
    private func send(_ endpoint: String, body: JSONValue, creds: Creds, lane: YouTubeLane, ticket: UInt64) async throws -> JSONValue {
        let prepared = Self.prepareBody(body, creds: creds, now: clock.now())
        // A screen gets one retry of a transient failure; background work a few (spec-server 2.2), and waits out
        // up to two cooldowns before giving up. A screen never retries a refusal: the cooldown answers it.
        let maxRetries = lane == .background ? 3 : 1
        let maxBlocked = lane == .background ? 2 : 0
        let detail = Self.requestDetail(body)
        var attempt = 0
        var blocked = 0
        while true {
            try Task.checkCancellation()
            try await governor.acquire(lane, label: "\(endpoint) \(detail)", ticket: attempt == 0 ? ticket : nil)
            do {
                let v = try await sendOnce(endpoint, body: prepared, creds: creds, detail: detail, attempt: attempt + 1)
                await governor.report(Self.outcome(endpoint, v), label: endpoint)
                if case .visitor(nil) = creds, let id = v.at("responseContext", "visitorData")?.stringValue {
                    settings.set(SettingsKey.profileFreshVisitor, id)
                }
                return v
            } catch SendError.rateLimited(let e) {
                await governor.report(.rateLimited, label: "\(endpoint) refused")
                guard blocked < maxBlocked else { throw e }
                blocked += 1
                attempt += 1
            } catch SendError.retryable(let e) {
                let offline: Bool
                switch e {
                case .network, .cancelled: offline = true
                default: offline = false
                }
                await governor.report(offline ? .neutral : .failure, label: endpoint)
                guard attempt < maxRetries, e != .cancelled else { throw e }
                try await clock.sleep(seconds: pow(3, Double(attempt)))
                attempt += 1
            } catch SendError.fatal(let e) {
                if case .http(let status, _) = e, status == 403 {
                    await governor.report(.failure, label: endpoint)
                } else {
                    await governor.report(.neutral, label: endpoint)
                }
                throw e
            }
        }
    }

    /// `player` answers carry YouTube's verdict in `playabilityStatus` (bot check / "try again later").
    static func outcome(_ endpoint: String, _ v: JSONValue) -> YouTubeOutcome {
        guard endpoint == "player" else { return .success }
        switch PlayabilityClassifier.classify(v) {
        case .botCheck: return .botCheck
        case .rateLimited: return .rateLimited
        default: return .success
        }
    }

    /// Plain GET (player script, history ping) through the governor. Throws `.network` on transport failure.
    /// With `cookie`, the SAPISIDHASH is computed when the slot is granted (a queued request may wait minutes).
    func get(_ url: URL, headers: [String: String], cookie: String? = nil) async throws -> HTTPResponse {
        try await governor.acquire(nil, label: "GET \(url.host ?? "")\(url.path.prefix(24))")
        var headers = headers
        if let cookie {
            headers["cookie"] = cookie
            if let sid = SAPISIDHash.sapisid(fromCookieHeader: cookie) {
                headers["authorization"] = SAPISIDHash.authorization(sapisid: sid, timestamp: clock.unixNow())
            }
        }
        let resp: HTTPResponse
        do {
            resp = try await http.send(HTTPRequest(method: .get, url: url, headers: headers, timeout: 20))
        } catch {
            await governor.report(.neutral)
            throw error
        }
        let text = resp.status == 403 ? resp.text : ""
        if resp.status == 429 || text.contains("Sorry") {
            await governor.report(.rateLimited, label: "GET \(url.host ?? "") refused")
        } else {
            await governor.report(resp.isSuccess ? .success : (resp.status >= 500 || resp.status == 403) ? .failure : .neutral)
        }
        return resp
    }

    // MARK: Body / headers

    /// Sets `context` (WEB_REMIX, yesterday's version, hl/gl, visitorData rules of spec-server 2.1).
    static func prepareBody(_ body: JSONValue, creds: Creds, now: Date) -> JSONValue {
        var o = body.objectValue ?? [:]
        let given = body.at("context", "client", "visitorData")?.stringValue
        var client: [String: JSONValue] = [
            "clientName": "WEB_REMIX",
            "clientVersion": .string(clientVersion(for: now)),
            "hl": "en",
            "gl": "US",
        ]
        if case .visitor(let v?) = creds {
            client["visitorData"] = .string(v)
        } else if let given {
            client["visitorData"] = .string(given)
        }
        o["context"] = ["client": .object(client), "user": [:]]
        return .object(o)
    }

    static func headers(body: JSONValue, creds: Creds, timestamp: Int) -> [String: String] {
        var h: [String: String] = [
            "user-agent": userAgent,
            "accept": "*/*",
            "origin": origin,
            "x-origin": origin,
            "referer": origin + "/",
            "x-goog-authuser": "0",
            "content-type": "application/json",
        ]
        switch creds {
        case .cookie(let cookie):
            if let sid = SAPISIDHash.sapisid(fromCookieHeader: cookie) {
                h["authorization"] = SAPISIDHash.authorization(sapisid: sid, timestamp: timestamp)
            }
            h["cookie"] = cookie
        case .visitor(let v?):
            h["x-goog-visitor-id"] = v
        default:
            break
        }
        if case .visitor(.some) = creds {} else if let v = body.at("context", "client", "visitorData")?.stringValue {
            h["x-goog-visitor-id"] = v
        }
        return h
    }

    static func requestDetail(_ body: JSONValue) -> String {
        for k in ["query", "videoId", "browseId", "playlistId"] {
            if let v = body[k]?.stringValue { return String(v.prefix(80)) }
        }
        return body["continuation"] != nil ? "continuation" : ""
    }

    private func sendOnce(_ endpoint: String, body: JSONValue, creds: Creds, detail: String, attempt: Int) async throws -> JSONValue {
        guard let url = URL(string: "\(Self.base)\(endpoint)?alt=json&prettyPrint=false") else {
            throw SendError.fatal(.badRequest("invalid endpoint \(endpoint)"))
        }
        let request = HTTPRequest(method: .post, url: url, headers: Self.headers(body: body, creds: creds, timestamp: clock.unixNow()),
                                  body: body.encoded(), timeout: 20)
        let started = clock.now()
        let entry = { [clock, log] (outcome: String, status: Int?, error: String?) in
            log.record(kind: "innertube", endpoint: endpoint, detail: "\(detail) [\(creds.label)]", outcome: outcome,
                       status: status, ms: Int(clock.now().timeIntervalSince(started) * 1000), attempt: attempt, error: error, at: clock.unixNow())
        }
        let resp: HTTPResponse
        do {
            resp = try await http.send(request)
        } catch {
            let e = YTPError.wrap(error)
            entry(e == .cancelled ? "cancelled" : "network-error", nil, e.message)
            throw SendError.retryable(e)
        }
        if !resp.isSuccess {
            let text = resp.text
            if resp.status == 429 || (resp.status == 403 && text.contains("Sorry")) {
                entry("rate-limited", resp.status, nil)
                throw SendError.rateLimited(.rateLimited("YouTube is temporarily rate-limiting this device (\(resp.status)); try again in a few minutes"))
            }
            let snippet = String(text.prefix(300))
            entry("http-error", resp.status, String(snippet.prefix(120)))
            let e = YTPError.http(status: resp.status, message: "youtube music \(endpoint) failed: \(resp.status) \(snippet)")
            throw (500..<600).contains(resp.status) ? SendError.retryable(e) : SendError.fatal(e)
        }
        let v: JSONValue
        do {
            v = try JSONValue.parse(resp.body)
        } catch {
            entry("error", resp.status, "reading body")
            throw SendError.retryable(YTPError.wrap(error))
        }
        entry("ok", resp.status, nil)
        // Only the saved sign-in drives the expiry state (a candidate being verified doesn't).
        if case .cookie(let c) = creds, c == storedCookie() { noteSession(v) }
        return v
    }

    // MARK: Pacing info

    /// Current spacing of background requests in ms (request log panel).
    public func paceGapMs() -> Int {
        let pace = Prefs.ImportPace(rawValue: settings.string(SettingsKey.importPace) ?? "") ?? .slow
        return Int(max(governor.limits.backgroundSpacing * 1000, Double(pace.baseGapMs)) * (1 + governor.limits.jitter / 2))
    }

    /// Pause between songs in import loops: 120 ms only at the original pace (the governor spaces the requests).
    public nonisolated func songGapSeconds() -> Double {
        (Prefs.ImportPace(rawValue: settings.string(SettingsKey.importPace) ?? "") ?? .slow) == .original ? 0.12 : 0
    }

    // MARK: Session tracking

    private func noteSession(_ v: JSONValue) {
        guard let loggedIn = PageParsers.loggedIn(v) else { return }
        if sessionLoggedIn == loggedIn { return }
        sessionLoggedIn = loggedIn
        if loggedIn {
            guard settings.string(SettingsKey.ytSessionExpired) != nil else { return }
            settings.set(SettingsKey.ytSessionExpired, nil)
        } else {
            guard settings.string(SettingsKey.ytSessionExpired) == nil else { return }
            Log.warn("YouTube treats the saved sign-in as signed out: it has expired")
            settings.set(SettingsKey.ytSessionExpired, String(clock.unixNow()))
        }
        changes.publish(.youtubeAuth(YouTubeAuthManager.readState(settings: settings, secrets: secrets)))
    }

    /// A new sign-in was saved (or signed out): forget what the old one did.
    public func resetSessionState() {
        sessionLoggedIn = nil
        settings.set(SettingsKey.ytSessionExpired, nil)
    }

    // MARK: Signature timestamp (spec-server 2.9)

    /// `signatureTimestamp` of the live player script: 12 h cache, 10 min retry after a failure (0 until known).
    public func signatureTimestamp() async -> Int {
        if let s = sts {
            let maxAge: Double = s.value == 0 ? 600 : 12 * 3600
            if clock.now().timeIntervalSince(s.at) < maxAge { return s.value }
        }
        let fresh: Int
        do {
            fresh = try await SignatureTimestamp.fetch(get: { url in try await self.get(url, headers: ["user-agent": Self.userAgent]) })
        } catch {
            Log.warn("couldn't read YouTube's player signature timestamp: \(error)")
            fresh = sts?.value ?? 0
        }
        sts = (fresh, clock.now())
        return fresh
    }

    func invalidateSignatureTimestamp() { sts = nil }

    // MARK: Version

    /// `1.YYYYMMDD.01.00` for yesterday (UTC).
    public static func clientVersion(for date: Date) -> String {
        let days = Int((date.timeIntervalSince1970 / 86400).rounded(.down)) - 1
        let (y, m, d) = civilFromDays(days)
        func pad(_ n: Int, _ w: Int) -> String { String(repeating: "0", count: max(0, w - String(n).count)) + String(n) }
        return "1.\(pad(y, 4))\(pad(m, 2))\(pad(d, 2)).01.00"
    }

    /// Howard Hinnant's days-from-epoch → (year, month, day).
    public static func civilFromDays(_ days: Int) -> (Int, Int, Int) {
        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365
        let y = yoe + era * 400
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let d = doy - (153 * mp + 2) / 5 + 1
        let m = mp < 10 ? mp + 3 : mp - 9
        return (m <= 2 ? y + 1 : y, m, d)
    }
}
