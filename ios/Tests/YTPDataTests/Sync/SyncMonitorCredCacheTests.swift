import Foundation
import Testing
import YTPCore
@testable import YTPData

@Suite("Server monitor, credentials, cache sync", .serialized)
struct SyncMonitorCredCacheTests {
    func monitor(_ server: FakeSyncServer, urls: [String], token: String? = nil) -> (ServerMonitor, ServerSettings) {
        let kv = InMemoryKV()
        let s = ServerSettings(settings: kv, secrets: InMemorySecretStore())
        s.urls = urls
        s.token = token
        return (ServerMonitor(settings: s, http: server, clock: SkewedClock(), random: SeededRandom(seed: 1)), s)
    }

    @Test func backoffScheduleAndReset() async throws {
        let server = try FakeSyncServer()
        server.reachable = false
        let (m, _) = monitor(server, urls: ["http://192.168.1.10:8080"])
        var delays: [Double] = []
        for _ in 0..<7 { _ = await m.probe(); delays.append(await m.nextDelay()) }
        #expect(delays == [15, 30, 60, 120, 300, 300, 300])
        await m.resetBackoff()
        _ = await m.probe()
        #expect(await m.nextDelay() == 15)
        server.reachable = true
        let p = await m.probe()
        #expect(p.state == .reachable)
        #expect(await m.nextDelay() == 300)   // periodic while reachable
    }

    @Test func transitions() async throws {
        let server = try FakeSyncServer(token: "tok")
        var (m, s) = monitor(server, urls: ["http://192.168.1.10:8080"])
        #expect(await m.probe().state == .unauthorized)
        s.token = "tok"
        #expect(await m.probe().state == .reachable)
        server.syncSupported = false
        #expect(await m.probe().state == .outdated)
        // NSAllowsArbitraryLoads: plain http to any host name is attempted (no blockedByATS any more).
        (m, s) = monitor(server, urls: ["http://nas.home.arpa:8080"], token: "tok")
        server.syncSupported = true
        #expect(await m.probe().state == .reachable)
        (m, s) = monitor(server, urls: [])
        #expect(await m.probe().state == .notConfigured)
    }

    @Test func oldServerIsOutdatedAndRecheckedSlowly() async throws {
        // A server from before sync: /api/auth/check works, /api/sync/info is the /api 404 fallback.
        let server = try FakeSyncServer(token: "tok")
        server.syncSupported = false
        let (m, s) = monitor(server, urls: ["http://192.168.0.243:8090"], token: "tok")
        #expect(await m.probe().state == .outdated)
        #expect(s.lastProbe == "192.168.0.243:8090: auth/check HTTP 200, sync/info HTTP 404")
        #expect(await m.nextDelay() == 300)
        #expect(await m.nextDelay() == 300)   // no retry storm
        s.token = nil
        #expect(await m.probe().state == .unauthorized)
        #expect(await m.nextDelay() == 300)
    }

    @Test func statusMappingFromHTTPAnswers() async throws {
        final class Canned: HTTPTransport, @unchecked Sendable {
            let check: Int, info: Int, fail: Bool
            init(check: Int = 200, info: Int = 200, fail: Bool = false) { self.check = check; self.info = info; self.fail = fail }
            func send(_ r: HTTPRequest) async throws -> HTTPResponse {
                if fail { throw YTPError.network("The request timed out.") }
                let json = ["Content-Type": "application/json"]
                if r.url.path.hasSuffix("auth/check") {
                    return HTTPResponse(status: check, headers: check == 200 ? json : [:], body: Data(#"{"required":false,"authenticated":true}"#.utf8))
                }
                return HTTPResponse(status: info, headers: json, body: Data(#"{"error":"x"}"#.utf8))
            }
        }
        func state(_ t: Canned) async -> SyncStatus.Reachability {
            let s = ServerSettings(settings: InMemoryKV(), secrets: InMemorySecretStore())
            s.urls = ["http://192.168.0.243:8090"]
            return await ServerMonitor(settings: s, http: t, clock: SkewedClock(), random: SeededRandom(seed: 1)).probe().state
        }
        #expect(await state(Canned(info: 404)) == .outdated)
        #expect(await state(Canned(info: 401)) == .unauthorized)
        #expect(await state(Canned(check: 401)) == .unauthorized)
        #expect(await state(Canned(fail: true)) == .unreachable("The request timed out."))
        #expect(await state(Canned(check: 404)) == .unreachable("The answer wasn't from a YTP server"))
        #expect(await state(Canned(info: 500)) == .unreachable("HTTP 500"))
    }

    @Test func localNetworkDenialIsDetectedForLANAddressesOnly() async throws {
        let server = try FakeSyncServer()
        server.reachable = false
        let net = FakeNetwork()
        net.access = .denied
        let kv = InMemoryKV()
        let s = ServerSettings(settings: kv, secrets: InMemorySecretStore())
        s.urls = ["http://192.168.0.243:8090", "http://100.64.0.9:8080"]
        let m = ServerMonitor(settings: s, http: server, clock: SkewedClock(), random: SeededRandom(seed: 1), network: net)
        #expect(await m.probe().state == .unreachable(ServerMonitor.localNetworkDenied))
        #expect(net.checks == ["192.168.0.243:8090"])   // the Tailscale address isn't on the local network
        #expect(s.lastProbe?.contains("iOS Local Network: denied") == true)
        // Access unknown (host down, no answer): plain "can't reach".
        net.access = .unknown
        #expect(await m.probe().state == .unreachable("offline"))
        // Reachable: the check ran alongside but doesn't matter.
        server.reachable = true
        #expect(await m.probe().state == .reachable)
        // The reachable probe's check runs alongside without being awaited: let it land first, or a slow machine
        // counts it after `before` and the prompt check below looks like two (seen on the Proxmox container).
        for _ in 0..<50 where net.checks.count < 3 { try await Task.sleep(nanoseconds: 10_000_000) }
        // Save fires the check (iOS prompt) for the LAN address right away.
        let before = net.checks.count
        await m.triggerLocalNetworkPrompt()
        for _ in 0..<50 where net.checks.count == before { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(net.checks.count == before + 1)
    }

    @Test func twoAddressesFallBackAndMustBeTheSameServer() async throws {
        let server = try FakeSyncServer()
        let other = try FakeSyncServer()
        other.serverId = "11111111111111111111111111111111"
        final class Router: HTTPTransport, @unchecked Sendable {
            let a: FakeSyncServer, b: FakeSyncServer
            init(a: FakeSyncServer, b: FakeSyncServer) { self.a = a; self.b = b }
            func send(_ r: HTTPRequest) async throws -> HTTPResponse { try await (r.url.host == "100.64.0.9" ? b : a).send(r) }
        }
        let kv = InMemoryKV()
        let s = ServerSettings(settings: kv, secrets: InMemorySecretStore())
        s.urls = ["http://192.168.1.10:8080", "http://100.64.0.9:8080"]
        let m = ServerMonitor(settings: s, http: Router(a: server, b: other), clock: SkewedClock(), random: SeededRandom(seed: 1))
        #expect(await m.probe().state == .wrongServer)
        server.reachable = false      // first address down: the second one is used
        let p = await m.probe()
        #expect(p.state == .reachable && p.url == "http://100.64.0.9:8080")
    }

    // MARK: credentials

    func credDevice(_ server: FakeSyncServer, url: String = "https://nas.example.com") throws -> Device {
        try Device(server: server, url: url, token: "tok")
    }

    @Test func serverCredentialsAreAdoptedIntoKeychainOnly() async throws {
        let server = try FakeSyncServer(token: "tok")
        server.credentialsStore["plex"] = ["url": "http://192.168.1.20:32400", "token": "PLEXTOKEN", "accountToken": "ACCT"]
        server.credentialsStore["lastfm"] = ["apiKey": "KEY", "apiSecret": "SECRET", "keysFromEnv": true, "sessionKey": "SK", "username": "alice"]
        server.credentialsStore["jellyfin"] = ["url": "http://j:8096", "token": "JT", "userId": "u", "user": "alice", "serverName": "Home", "deviceId": "dev1"]
        let d = try credDevice(server)
        d.db.exec("INSERT INTO plex_matches(video_id,matched,checked_at) VALUES('aaaaaaaaaaa',1,1)")
        let st = await d.syncNow()
        #expect(st.credentials == .ok)
        #expect(d.h.secrets.secret(SecretKey.plexToken) == "PLEXTOKEN" && d.h.secrets.secret(SecretKey.plexAccountToken) == "ACCT")
        #expect(d.h.secrets.secret(SecretKey.lastfmApiKey) == "KEY" && d.h.secrets.secret(SecretKey.lastfmApiSecret) == "SECRET")
        #expect(d.h.secrets.secret(SecretKey.lastfmSessionKey) == "SK" && d.h.secrets.secret(SecretKey.jellyfinToken) == "JT")
        #expect(d.kv.string("plex.url") == "http://192.168.1.20:32400" && d.kv.string("lastfm.username") == "alice")
        #expect(d.kv.string("jellyfin.device_id") == "dev1")
        #expect(d.count("SELECT COUNT(*) FROM plex_matches") == 0)       // url changed: matches dropped
        // The clients read them at once.
        #expect(d.h.services.plex.isConfigured() && d.h.services.lastfm.hasSession)
        // No secret anywhere in SQLite (settings, caches, anything).
        for secret in ["PLEXTOKEN", "ACCT", "SECRET", "SK", "JT"] {
            let hits = try d.db.query("SELECT key FROM settings WHERE value LIKE ?1", ["%\(secret)%"]).compactMap { $0[0].text }
            let keysOnly = hits.filter { !$0.hasPrefix("sync.cred.") }
            #expect(keysOnly.isEmpty, "\(secret) leaked into \(keysOnly)")
        }
        #expect(d.kv.string("sync.cred.plex")?.count == 64)
    }

    @Test func threeWayRule() async throws {
        let server = try FakeSyncServer(token: "tok")
        server.credentialsStore["plex"] = ["url": "http://p:32400", "token": "T1"]
        let d = try credDevice(server)
        await d.syncNow()
        #expect(d.h.secrets.secret(SecretKey.plexToken) == "T1")
        // present, fingerprint equal: the phone's own choice stands (disconnect on the phone).
        d.h.secrets.setSecret(SecretKey.plexToken, nil); d.kv.set("plex.url", nil)
        await d.syncNow()
        #expect(d.h.secrets.secret(SecretKey.plexToken) == nil)
        // present, fingerprint differs: adopt.
        server.credentialsStore["plex"] = ["url": "http://p:32400", "token": "T2"]
        await d.syncNow()
        #expect(d.h.secrets.secret(SecretKey.plexToken) == "T2")
        // server null + phone has one: push, and remember what was pushed.
        d.h.secrets.setSecret(SecretKey.jellyfinToken, "JTOK"); d.kv.set("jellyfin.url", "http://j:8096")
        await d.syncNow()
        #expect(server.credentialsStore["jellyfin"]?["token"]?.stringValue == "JTOK")
        #expect(d.kv.string("sync.cred.jellyfin") != nil)
        // server null + phone none: nothing.
        #expect(server.credentialsStore["lastfm"] == nil)
        // the server's "exists" answer means a second push doesn't overwrite.
        d.h.secrets.setSecret(SecretKey.jellyfinToken, "OTHER")
        server.credentialsStore["jellyfin"] = nil
        server.credentialsStore["jellyfin"] = ["url": "http://j:8096", "token": "SERVER"]
        await d.syncNow()
        #expect(d.h.secrets.secret(SecretKey.jellyfinToken) == "SERVER")   // adopted, not overwritten
    }

    @Test func serverLastfmKeysWithoutSessionDoNotDropThePhonesSignIn() async throws {
        // The server has env API keys but nobody signed in there; the phone is signed in with the same key.
        let server = try FakeSyncServer(token: "tok")
        server.lastfmEnvKey = "KEY"
        server.credentialsStore["lastfm"] = ["apiKey": "KEY", "apiSecret": "SECRET", "keysFromEnv": true, "sessionKey": .null, "username": .null]
        let d = try credDevice(server)
        d.h.secrets.setSecret(SecretKey.lastfmApiKey, "KEY"); d.h.secrets.setSecret(SecretKey.lastfmApiSecret, "SECRET")
        d.h.secrets.setSecret(SecretKey.lastfmSessionKey, "PHONESK"); d.kv.set("lastfm.username", "bob")
        #expect(await d.syncNow().credentials == .ok)
        #expect(d.h.secrets.secret(SecretKey.lastfmSessionKey) == "PHONESK")
        #expect(server.credentialsStore["lastfm"]?["sessionKey"]?.stringValue == "PHONESK")   // seeded the server
        // Another key on the phone: the server refuses (key_mismatch) and the phone keeps its own sign-in.
        let server2 = try FakeSyncServer(token: "tok")
        server2.lastfmEnvKey = "KEY"
        server2.credentialsStore["lastfm"] = ["apiKey": "KEY", "apiSecret": "SECRET", "keysFromEnv": true, "sessionKey": .null, "username": .null]
        let d2 = try credDevice(server2)
        d2.h.secrets.setSecret(SecretKey.lastfmApiKey, "OTHER"); d2.h.secrets.setSecret(SecretKey.lastfmApiSecret, "S2")
        d2.h.secrets.setSecret(SecretKey.lastfmSessionKey, "SK2")
        await d2.syncNow()
        #expect(d2.h.secrets.secret(SecretKey.lastfmSessionKey) == "SK2" && d2.h.secrets.secret(SecretKey.lastfmApiKey) == "OTHER")
        #expect(server2.credentialsStore["lastfm"]?["sessionKey"]?.stringValue == nil)
        // A phone with no Last.fm at all still receives the server's keys (to sign in with them).
        let d3 = try credDevice(server2)
        await d3.syncNow()
        #expect(d3.h.secrets.secret(SecretKey.lastfmApiKey) == "KEY")
    }

    @Test func gates() async throws {
        let noToken = try FakeSyncServer()   // server without YTP_ACCESS_TOKEN
        noToken.credentialsStore["plex"] = ["url": "http://p", "token": "T"]
        var d = try Device(server: noToken, url: "https://x.example.com")
        #expect(await d.syncNow().credentials == .noServerToken)
        #expect(d.h.secrets.secret(SecretKey.plexToken) == nil)
        let tok = try FakeSyncServer(token: "tok")
        tok.credentialsStore["plex"] = ["url": "http://p", "token": "T"]
        d = try Device(server: tok, url: "http://192.168.1.10:8080", token: "tok")
        #expect(await d.syncNow().credentials == .insecureAddress)
        #expect(d.h.secrets.secret(SecretKey.plexToken) == nil)
        d.kv.set("sync.credentials_http", "1")
        #expect(await d.syncNow().credentials == .ok)
        #expect(d.h.secrets.secret(SecretKey.plexToken) == "T")
        d.kv.set("sync.credentials", "0")
        #expect(await d.syncNow().credentials == .off)
        // Tailscale addresses count as secure without the override.
        let ts = try Device(server: tok, url: "http://100.101.102.103:8080", token: "tok")
        #expect(await ts.syncNow().credentials == .ok)
    }

    @Test func aServerErrorDuringCredentialsDoesNotBreakSync() async throws {
        let server = try FakeSyncServer(token: "tok")
        server.failNextCredentialCalls = 1
        let d = try credDevice(server)
        try await d.like("aaaaaaaaaaa")
        let st = await d.syncNow()
        if case .error = st.credentials {} else { Issue.record("expected error state") }
        #expect(server.count("SELECT COUNT(*) FROM liked") == 1)
    }

    // MARK: cache planner

    func f(_ id: String, _ bytes: Int64, _ mtime: Int) -> CacheListing.File { .init(videoId: id, name: "N [\(id)].mp3", bytes: bytes, mtime: mtime) }
    func local(_ id: String, _ bytes: Int64, _ mtime: Int, pinned: Bool, ext: String = "mp3") -> LocalCacheFile {
        .init(videoId: id, url: URL(fileURLWithPath: "/tmp/\(id).\(ext)"), bytes: bytes, modified: mtime, pinned: pinned)
    }

    @Test func plannerCapAndSkipsLocal() {
        let listing = [f("a", 400, 10), f("b", 400, 30), f("c", 400, 20), f("d", 100, 5)]
        // newest first b(400), c(400); a would reach 1200 > 1000: the greedy prefix stops.
        #expect(CachePlanner.desiredDownloads(listing: listing, local: [], capBytes: 1000).map(\.videoId) == ["b", "c"])
        // b is already local (root m4a): skipped, then c, a fit.
        let got = CachePlanner.desiredDownloads(listing: listing, local: [local("b", 1, 1, pinned: false, ext: "m4a")], capBytes: 1000)
        #expect(got.map(\.videoId) == ["c", "a", "d"])
    }

    @Test func plannerEvictsOldestNotDesired() {
        let pinned = [local("o1", 400, 1, pinned: true), local("o2", 400, 2, pinned: true), local("keep", 100, 0, pinned: true)]
        #expect(CachePlanner.evictions(pinned: pinned, desired: [], incoming: 100, capBytes: 1000)?.isEmpty == true)
        let ev = CachePlanner.evictions(pinned: pinned, desired: ["keep"], incoming: 500, capBytes: 1000)
        #expect(ev?.map(\.videoId) == ["o1"] || ev?.map(\.videoId) == ["o1", "o2"])
        #expect(ev?.first?.videoId == "o1")
        // Can't fit even after evicting everything evictable.
        #expect(CachePlanner.evictions(pinned: pinned, desired: ["o1", "o2", "keep"], incoming: 500, capBytes: 1000) == nil)
    }

    @Test func plannerUploadCandidates() {
        let now = 1_000_000
        let files = [local("aaaaaaaaaaa", 10, now - 60, pinned: false, ext: "m4a"),     // ok
                     local("bbbbbbbbbbb", 10, now - 120, pinned: false, ext: "m4a"),    // server has it
                     local("ccccccccccc", 10, now - 180, pinned: true, ext: "mp3"),     // pinned: never
                     local("ddddddddddd", 10, now - 240, pinned: false, ext: "m4a"),    // stored already
                     local("eeeeeeeeeee", 10, now - 300, pinned: false, ext: "m4a"),    // failed twice: retry
                     local("fffffffffff", 10, now - 360, pinned: false, ext: "m4a"),    // failed 3 times: give up
                     local("ggggggggggg", 10, now - 4 * 3600, pinned: false, ext: "m4a"), // stale by 3 h retention
                     local("hhhhhhhhhhh", 999, now - 10, pinned: false, ext: "m4a"),    // too large
                     local("not-yt-id", 10, now - 10, pinned: false, ext: "m4a")]
        let rec = ["ddddddddddd": CachePlanner.UploadRecord(status: "stored", attempts: 1), "eeeeeeeeeee": .init(status: "failed", attempts: 2),
                   "fffffffffff": .init(status: "failed", attempts: 3)]
        let got = CachePlanner.uploadCandidates(local: files, serverIds: ["bbbbbbbbbbb"], records: rec, maxBytes: 100, retentionHours: 3, now: now)
        #expect(got.map(\.videoId) == ["aaaaaaaaaaa", "eeeeeeeeeee"])
        #expect(CachePlanner.uploadCandidates(local: files, serverIds: [], records: [:], maxBytes: 100, retentionHours: 0, now: now).isEmpty)
        #expect(CachePlanner.uploadCandidates(local: files, serverIds: [], records: [:], maxBytes: 1000, retentionHours: -1, now: now, limit: 2).count == 2)
    }

    @Test func pinnedFileNames() {
        #expect(CachePlanner.pinnedFileName(listingName: "A/B - T: x [abcdefghijk].mp3", videoId: "abcdefghijk") == "A-B - T - x [abcdefghijk].mp3")
        #expect(CachePlanner.pinnedFileName(listingName: "../../evil.mp3", videoId: "abcdefghijk") == "[abcdefghijk].mp3")
        #expect(CachePlanner.looksLikeMP3(Data("ID3x".utf8)) && CachePlanner.looksLikeMP3(Data([0xFF, 0xFB, 0x90])) && !CachePlanner.looksLikeMP3(Data("RIFF".utf8)))
    }

    // MARK: cache executor

    func mp3(_ n: Int) -> Data { Data("ID3".utf8) + Data(repeating: 9, count: n - 3) }

    @Test func downloadsRespectToggleCapAndWiFiGate() async throws {
        let server = try FakeSyncServer(token: "tok")
        server.cacheFiles["aaaaaaaaaaa"] = ("X - A [aaaaaaaaaaa].mp3", mp3(600_000), 30)
        server.cacheFiles["bbbbbbbbbbb"] = ("X - B [bbbbbbbbbbb].mp3", mp3(600_000), 20)
        let d = try Device(server: server, url: "https://x.example.com", token: "tok")
        d.kv.set("sync.cache_cap_mb", "500")
        // Toggle off: nothing is fetched.
        await d.syncNow()
        #expect(server.downloads.isEmpty)
        d.kv.set("sync.cache_download", "1")
        // Cellular: gate closed.
        d.network.unmetered = false
        await d.syncNow()
        #expect(server.downloads.isEmpty)
        d.network.unmetered = true
        await d.syncNow()
        #expect(d.cache.pinnedIds == ["aaaaaaaaaaa", "bbbbbbbbbbb"])   // 1.2 MB fits the 500 MB cap
        let st = await d.sync.status()
        #expect(st.cache.pinnedFiles == 2 && st.cache.capBytes == 500 * 1_048_576 && st.cache.serverCacheHours == 3)
        // A second run downloads nothing more.
        let n = server.downloads.count
        await d.syncNow()
        #expect(server.downloads.count == n)
    }

    @Test func noLimitDownloadsEverythingAndShowsProgress() async throws {
        let server = try FakeSyncServer(token: "tok")
        // More than one run's batch, so the service chains runs until everything is on the phone.
        let n = CacheSync.maxDownloadsPerRun + 7
        for i in 0..<n {
            let id = String(format: "song%07d", i)
            server.cacheFiles[id] = ("X - \(i) [\(id)].mp3", mp3(2000), 1000 + i)
        }
        let d = try Device(server: server, url: "https://x.example.com", token: "tok")
        d.kv.set("sync.cache_download", "1")
        d.kv.set("sync.cache_cap_mb", "0")
        #expect(d.settings.cacheUnlimited && d.settings.cacheCapBytes == nil)
        await d.syncNow()
        #expect(d.cache.pinnedIds.count == n)
        let p = await d.sync.cacheProgress()
        #expect(p == CacheDownloadProgress(serverFiles: n, targetFiles: n, targetBytes: Int64(n * 2000), haveFiles: n, haveBytes: Int64(n * 2000)))
        #expect(await d.sync.status().cache.capBytes == 0)
        // An existing cap value is kept as it is; an unknown one falls back to 2 GB.
        d.kv.set("sync.cache_cap_mb", "5000")
        #expect(d.settings.cacheCapMB == 5000 && !d.settings.cacheUnlimited)
        d.kv.set("sync.cache_cap_mb", "123")
        #expect(d.settings.cacheCapMB == 2000)
    }

    @Test func freeSpaceFloorPausesDownloadsAndTheyResume() async throws {
        let server = try FakeSyncServer(token: "tok")
        server.cacheFiles["aaaaaaaaaaa"] = ("X - A [aaaaaaaaaaa].mp3", mp3(600_000), 30)
        server.cacheFiles["bbbbbbbbbbb"] = ("X - B [bbbbbbbbbbb].mp3", mp3(600_000), 20)
        let d = try Device(server: server, url: "https://x.example.com", token: "tok")
        d.kv.set("sync.cache_download", "1")
        d.kv.set("sync.cache_cap_mb", "0")
        d.disk.bytes = ServerSettings.freeSpaceFloorBytes + 100_000   // below the floor once a 600 kB song lands
        await d.syncNow()
        #expect(d.cache.pinnedIds.isEmpty && server.downloads.isEmpty)
        var p = await d.sync.cacheProgress()
        #expect(p?.pausedForSpace == true && p?.haveFiles == 0 && p?.targetFiles == 2)
        d.disk.bytes = 50 * 1_073_741_824
        await d.syncNow()
        #expect(d.cache.pinnedIds == ["aaaaaaaaaaa", "bbbbbbbbbbb"])
        p = await d.sync.cacheProgress()
        #expect(p?.pausedForSpace == false && p?.haveFiles == 2)
    }

    @Test func progressCountsTheCapWindow() {
        let listing = [CacheListing.File(videoId: "a", name: "a", bytes: 600, mtime: 3), CacheListing.File(videoId: "b", name: "b", bytes: 300, mtime: 2),
                       CacheListing.File(videoId: "c", name: "c", bytes: 300, mtime: 1)]
        let have = [local("b", 300, 1, pinned: true, ext: "mp3")]
        var p = CachePlanner.progress(listing: listing, local: have, capBytes: 1000)
        #expect(p.serverFiles == 3 && p.targetFiles == 2 && p.targetBytes == 900 && p.haveFiles == 1 && p.haveBytes == 300)
        p = CachePlanner.progress(listing: listing, local: have, capBytes: nil)
        #expect(p.targetFiles == 3 && p.targetBytes == 1200)
    }

    @Test func corruptDownloadsAreDiscarded() async throws {
        let server = try FakeSyncServer(token: "tok")
        server.cacheFiles["aaaaaaaaaaa"] = ("X - A [aaaaaaaaaaa].mp3", Data(repeating: 0, count: 5000), 30)   // no ID3/sync
        let d = try Device(server: server, url: "https://x.example.com", token: "tok")
        d.kv.set("sync.cache_download", "1")
        await d.syncNow()
        #expect(d.cache.pinnedIds.isEmpty)
    }

    @Test func uploadsPhoneCopiesTheServerLacks() async throws {
        let server = try FakeSyncServer(token: "tok")
        let d = try Device(server: server, url: "https://x.example.com", token: "tok")
        d.cache.addPlayCopy("aaaaaaaaaaa", bytes: 2000, modified: Int(Date().timeIntervalSince1970))
        d.kv.set("sync.cache_upload", "1")
        d.kv.set("prefs.audio_cache_hours", "-1")
        d.h.services.store.tracks.upsert([T("aaaaaaaaaaa", "Up Title", "Up Artist")])
        d.network.unmetered = false
        await d.syncNow()
        #expect(server.cacheFiles.isEmpty)
        d.network.unmetered = true
        await d.syncNow()
        #expect(server.cacheFiles["aaaaaaaaaaa"] != nil)
        #expect(try d.db.queryOne("SELECT status FROM sync_cache_uploads WHERE video_id='aaaaaaaaaaa'")?[0].text == "stored")
        #expect(server.uploadedTracks["aaaaaaaaaaa"] != nil)
        // Pinned files are never uploaded, and a stored song isn't sent twice.
        await d.syncNow()
        #expect(d.count("SELECT attempts FROM sync_cache_uploads") == 1)
    }

    @Test func uploadsStayOffWhenTheServerRefuses() async throws {
        let server = try FakeSyncServer(token: "tok")
        server.uploadsEnabled = false
        let d = try Device(server: server, url: "https://x.example.com", token: "tok")
        d.cache.addPlayCopy("aaaaaaaaaaa", bytes: 2000, modified: Int(Date().timeIntervalSince1970))
        d.kv.set("sync.cache_upload", "1")
        let st = await d.syncNow()
        #expect(server.cacheFiles.isEmpty)
        #expect(st.cache.uploadsBlockedReason != nil)
    }
}

final class InMemoryKV: KeyValueStore, @unchecked Sendable {
    private let lock = NSLock()
    private var v: [String: String] = [:]
    func string(_ key: String) -> String? { lock.withLock { v[key] } }
    func set(_ key: String, _ value: String?) { lock.withLock { v[key] = value } }
    func deleteAll(withPrefix prefix: String) { lock.withLock { v = v.filter { !$0.key.hasPrefix(prefix) } } }
}
