import Foundation
import Testing
import YTPCore
@testable import YTPData

@Suite("Sync wire format, addresses, helpers")
struct SyncWireTests {
    @Test func decodesTheContractExamplesTolerantly() throws {
        let info = try JSONDecoder().decode(SyncInfo.self, from: Fixture.data("sync/info.json"))
        #expect(info.protocolVersion == 1 && info.seq == 1234 && info.cache?.uploads == true && info.cache?.maxUploadBytes == 209_715_200)
        let page = try JSONDecoder().decode(ChangesPage.self, from: Fixture.data("sync/changes_page.json"))
        #expect(page.next == 41 && page.hasMore && page.changes.count == 3)
        #expect(page.changes[0].key == "local\u{1F}dQw4w9WgXcQ")
        #expect(EntityCodec.validate(page.changes[0]) == nil)
        #expect(EntityCodec.validate(page.changes[1]) == "unknown entity")   // skipped, cursor still moves
        #expect(EntityCodec.validate(page.changes[2]) == nil)               // explicit nulls decode
    }

    @Test func encodesPushWithExplicitNullData() throws {
        let c = SyncChange(entity: "liked", key: "local\u{1F}abcdefghijk", deleted: true, changedAt: 1_764_590_002_000)
        let v = try JSONValue.parse(JSONEncoder().encode(PushRequest(deviceId: "dev", changes: [c])))
        #expect(v["deviceId"]?.stringValue == "dev")
        let ch = try #require(v["changes"]?[0])
        #expect(ch["data"] == .null && ch["deleted"]?.boolValue == true && ch["seq"] == nil)
        #expect(ch["key"]?.stringValue == "local\u{1F}abcdefghijk")
    }

    @Test func validationRejectsBadRows() {
        func liked(status: String = "matched", key: String = "local\u{1F}abcdefghijk", vid: String? = "abcdefghijk") -> SyncChange {
            SyncChange(entity: "liked", key: key, deleted: false, changedAt: 1, data: .object([
                "provider": "local", "providerId": "abcdefghijk", "title": "t", "artist": "a", "status": .string(status),
                "addedAt": 1, "videoId": vid.map { .string($0) } ?? .null]))
        }
        #expect(EntityCodec.validate(liked()) == nil)
        #expect(EntityCodec.validate(liked(status: "weird")) != nil)
        #expect(EntityCodec.validate(liked(key: "local\u{1F}other")) != nil)
        #expect(EntityCodec.validate(liked(vid: "bad id!")) != nil)
        let pl = SyncChange(entity: "playlist", key: "NOTHEX", deleted: false, changedAt: 1, data: .object(["uid": "NOTHEX", "name": "x", "createdAt": 1, "updatedAt": 1, "items": [], "tracks": []]))
        #expect(EntityCodec.validate(pl) != nil)
        let st = SyncChange(entity: "setting", key: "plex.token", deleted: false, changedAt: 1, data: .object(["value": "x"]))
        #expect(EntityCodec.validate(st) != nil)
    }

    @Test func normalizesAddresses() {
        #expect(ServerAddress.normalize("192.168.1.10:8080") == "http://192.168.1.10:8080")
        #expect(ServerAddress.normalize("  HTTPS://NAS.Tail.TS.NET/ ") == "https://nas.tail.ts.net")
        #expect(ServerAddress.normalize("http://nas:8080/api/") == "http://nas:8080")
        #expect(ServerAddress.normalize("https://box.example.com/ytp/api") == "https://box.example.com/ytp")
        #expect(ServerAddress.normalize("ftp://x") == nil)
        #expect(ServerAddress.normalize("") == nil)
    }

    @Test func normalizesTypedAddresses() {
        // The user's NAS, as typed on the phone: scheme optional, whitespace and trailing slashes trimmed, port kept.
        for typed in ["192.168.0.243:8090", " http://192.168.0.243:8090/ ", "HTTP://192.168.0.243:8090//", "192.168.0.243 :8090",
                      "http://192.168.0.243:8090/api", "http://192.168.0.243:8090/?token=x#frag"] {
            #expect(ServerAddress.normalize(typed) == "http://192.168.0.243:8090", "\(typed)")
        }
        #expect(ServerAddress.normalize("ytplay.local:8090") == "http://ytplay.local:8090")
        #expect(ServerAddress.normalize("http://YTPlay.Local.:8090/") == "http://ytplay.local:8090")
        #expect(ServerAddress.normalize("ytplay.local") == "http://ytplay.local")
        #expect(ServerAddress.normalize("nas") == "http://nas")
        #expect(ServerAddress.normalize("100.101.102.103:8080") == "http://100.101.102.103:8080")
        #expect(ServerAddress.normalize("nas.tail1234.ts.net") == "https://nas.tail1234.ts.net")
        #expect(ServerAddress.normalize("nas.tail1234.ts.net:8080") == "http://nas.tail1234.ts.net:8080")
        #expect(ServerAddress.normalize("http://[fd00::1]:8080/") == "http://[fd00::1]:8080")
        #expect(ServerAddress.normalize("http://nas:99999") == nil)
        #expect(ServerAddress.normalize("http://na s,local") == nil)
        #expect(ServerAddress.normalize("   ") == nil)
        #expect(ServerAddress.port(of: "http://192.168.0.243:8090") == 8090)
        #expect(ServerAddress.port(of: "https://nas.tail1234.ts.net") == 443)
        #expect(ServerAddress.port(of: "http://nas") == 80)
        #expect(ServerAddress.label(of: "http://192.168.0.243:8090") == "192.168.0.243:8090")
    }

    @Test func localNetworkAddresses() {
        for h in ["192.168.0.243", "10.0.0.2", "172.16.5.1", "172.31.255.1", "169.254.1.1", "ytplay.local", "nas", "[fe80::1]", "fd00::1"] {
            #expect(ServerAddress.isLocalNetwork(h), "\(h)")
        }
        for h in ["100.64.0.1", "172.32.0.1", "8.8.8.8", "nas.tail1234.ts.net", "example.com", "localhost", "2001:db8::1"] {
            #expect(!ServerAddress.isLocalNetwork(h), "\(h)")
        }
        #expect(ServerAddress.needsLocalNetwork("http://192.168.0.243:8090"))
        #expect(!ServerAddress.needsLocalNetwork("https://nas.tail1234.ts.net"))
    }

    @Test func statusCopy() {
        typealias R = SyncStatus.Reachability
        #expect(SyncStatusText.headline(.outdated, activeURL: nil, hasToken: true) == "Server reachable, but it needs the sync update.")
        #expect(SyncStatusText.headline(.unauthorized, activeURL: nil, hasToken: false).hasPrefix("Access token missing or wrong"))
        #expect(SyncStatusText.headline(.unauthorized, activeURL: nil, hasToken: false).contains("YTP_ACCESS_TOKEN"))
        #expect(SyncStatusText.headline(.unauthorized, activeURL: nil, hasToken: true).hasPrefix("Access token missing or wrong"))
        #expect(SyncStatusText.headline(.unreachable("timed out"), activeURL: nil, hasToken: false) == "Can't reach the server. Working offline.")
        #expect(SyncStatusText.headline(.reachable, activeURL: "http://192.168.0.243:8090", hasToken: true) == "Connected via 192.168.0.243")
        let denied = R.unreachable(ServerMonitor.localNetworkDenied)
        #expect(SyncStatusText.isLocalNetworkDenied(denied) && !SyncStatusText.isLocalNetworkDenied(.unreachable("x")))
        #expect(SyncStatusText.hint(denied, urls: ["http://192.168.0.243:8090"]) == SyncStatusText.localNetworkHint)
        #expect(SyncStatusText.hint(.unreachable("x"), urls: ["http://192.168.0.243:8090"])?.hasPrefix(SyncStatusText.localNetworkHint) == true)
        #expect(SyncStatusText.hint(.unreachable("x"), urls: ["https://nas.tail1234.ts.net"]) == nil)
        #expect(SyncStatusText.hint(.outdated, urls: ["http://192.168.0.243:8090"]) == nil)
    }

    @Test func secureTransport() {
        #expect(SyncTransportSecurity.isProtected("https://x.example.com"))
        #expect(SyncTransportSecurity.isProtected("http://100.64.0.1:8080") && SyncTransportSecurity.isProtected("http://100.127.255.1"))
        #expect(!SyncTransportSecurity.isProtected("http://100.128.0.1") && !SyncTransportSecurity.isProtected("http://192.168.1.2"))
        #expect(SyncTransportSecurity.isProtected("http://nas.tail1234.ts.net:8080"))
    }

    @Test func streamingSHA256MatchesDigest() throws {
        for n in [0, 1, 55, 56, 63, 64, 65, 1000, 3_000_000] {
            let data = Data((0..<n).map { UInt8(truncatingIfNeeded: $0 &* 31) })
            var s = StreamingSHA256()
            var off = 0
            while off < n { let e = min(off + 777, n); s.update(data.subdata(in: off..<e)); off = e }
            #expect(Digest.hex(s.finish()) == Digest.hex(Digest.sha256(data)), "n=\(n)")
        }
    }

    @Test func canonicalJSONSortsKeys() {
        let v: JSONValue = ["b": 1, "a": ["z": "x", "y": true], "c": nil]
        #expect(CanonicalJSON.string(v) == #"{"a":{"y":true,"z":"x"},"b":1,"c":null}"#)
    }

    @Test func resumableChunkedDownload() async throws {
        let server = try FakeSyncServer()
        let data = Data((0..<(20 * 1024 * 1024)).map { UInt8(truncatingIfNeeded: $0) })
        server.cacheFiles["abcdefghijk"] = ("A [abcdefghijk].mp3", data, 1)
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("xfer-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let t = HTTPCacheTransfer(http: server, directory: dir)
        let client = SyncClient(http: server, deviceId: "d", token: nil)
        let req = try client.cacheDownloadRequest(base: "http://x", videoId: "abcdefghijk")
        // A partial file from an earlier attempt is resumed, not restarted.
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let part = dir.appendingPathComponent("dl-abcdefghijk-\(data.count).part")
        try data.prefix(9 * 1024 * 1024).write(to: part)
        let out = try await t.download(req, expectedBytes: Int64(data.count))
        #expect(try Data(contentsOf: out) == data)
        #expect(server.downloads.count == 2)   // bytes 9..17 MiB, 17..20 MiB
    }
}
