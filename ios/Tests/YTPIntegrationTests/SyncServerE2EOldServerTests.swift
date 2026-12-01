import Foundation
import Testing
import YTPCore
@testable import YTPData

/// Against a REAL server from before sync (it has `/api/auth/check` and the web API, no `/api/sync/*`). Skipped unless
/// `YTP_SYNC_E2E_OLD=1`; needs `YTP_SYNC_OLD_URL` and `YTP_SYNC_OLD_TOKEN` (the server's YTP_ACCESS_TOKEN). Start one with
/// a worktree of a pre-sync commit: `cargo build --release --no-default-features`, then run it with a temp YTP_DATA_DIR,
/// YTP_BIND and YTP_ACCESS_TOKEN.
private let oldEnv = ProcessInfo.processInfo.environment

@Suite("SyncServerE2EOldServer", .serialized, .enabled(if: oldEnv["YTP_SYNC_E2E_OLD"] == "1"))
struct SyncServerE2EOldServer {
    let base = oldEnv["YTP_SYNC_OLD_URL"] ?? "http://127.0.0.1:18081"
    let token = oldEnv["YTP_SYNC_OLD_TOKEN"] ?? ""

    func phone(token: String?, typed: String? = nil) throws -> (SyncService, ServerSettings, ServerMonitor) {
        let store = try DataStore(url: URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("e2e-old-\(UUID().uuidString)/ytp.sqlite3"))
        let secrets = InMemorySecretStore()
        let s = ServerSettings(settings: store.settings, secrets: secrets)
        s.urls = [typed ?? base]
        s.token = token
        let http = URLSessionTransport()
        let svc = SyncService(store: store, settings: store.settings, secrets: secrets, http: http, clock: SystemClock(), random: SystemRandom(),
                              changes: ChangeBroadcaster(), cache: E2ECache(), transfer: HTTPCacheTransfer(http: http), network: AlwaysUnmetered())
        let monitor = ServerMonitor(settings: s, http: http, clock: SystemClock(), random: SystemRandom())
        return (svc, s, monitor)
    }

    @Test func rightTokenSaysTheServerNeedsTheSyncUpdate() async throws {
        // Typed the way a user might: no scheme, a trailing slash and spaces.
        let typed = "  " + base.replacingOccurrences(of: "http://", with: "") + "/ "
        let (svc, s, monitor) = try phone(token: token, typed: typed)
        #expect(s.urls == [base])
        let st = await svc.syncNow()
        #expect(st.reachability == .outdated)
        #expect(SyncStatusText.headline(st.reachability, activeURL: nil, hasToken: true) == "Server reachable, but it needs the sync update.")
        let note = try #require(await svc.lastProbe())
        #expect(note.hasSuffix("auth/check HTTP 200, sync/info HTTP 404"), "\(note)")
        // No retry storm: the next check is at the slow interval.
        #expect(await monitor.probe().state == .outdated)
        #expect(await monitor.nextDelay() == ServerMonitor.periodic)
        #expect(await monitor.nextDelay() == ServerMonitor.periodic)
    }

    @Test func missingOrWrongTokenIsUnauthorized() async throws {
        for t in [nil, "definitely-wrong"] as [String?] {
            let (svc, _, _) = try phone(token: t)
            let st = await svc.syncNow()
            #expect(st.reachability == .unauthorized)
            #expect(SyncStatusText.headline(st.reachability, activeURL: nil, hasToken: t != nil).hasPrefix("Access token missing or wrong"))
        }
    }

    @Test func nothingListeningIsUnreachable() async throws {
        let (svc, _, _) = try phone(token: token, typed: "http://127.0.0.1:9")
        let st = await svc.syncNow()
        guard case .unreachable = st.reachability else { Issue.record("got \(st.reachability)"); return }
        #expect(SyncStatusText.headline(st.reachability, activeURL: nil, hasToken: true) == "Can't reach the server. Working offline.")
        #expect(await svc.lastProbe()?.hasPrefix("127.0.0.1:9: auth/check: ") == true)
    }
}
