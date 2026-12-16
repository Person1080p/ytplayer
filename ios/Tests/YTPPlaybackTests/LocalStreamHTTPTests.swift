import Foundation
import Testing
@testable import YTPPlayback

@Suite("LocalStreamHTTP")
struct LocalStreamHTTPTests {
    @Test func routesPlaylistAndMediaOnLoopback() {
        let pl = CastHTTPRequest(method: "GET", path: "/s/abc123def456/index.m3u8")
        #expect(LocalStreamHTTP.route(pl, peer: "127.0.0.1") == .playlist(token: "abc123def456", headOnly: false))
        #expect(LocalStreamHTTP.route(pl, peer: "::1") == .playlist(token: "abc123def456", headOnly: false))
        #expect(LocalStreamHTTP.route(pl, peer: "::ffff:127.0.0.1") == .playlist(token: "abc123def456", headOnly: false))

        let head = CastHTTPRequest(method: "HEAD", path: "/s/abc123def456/audio.m4a", headers: ["range": "bytes=0-1023"])
        #expect(LocalStreamHTTP.route(head, peer: "127.0.0.1") == .media(token: "abc123def456", rangeHeader: "bytes=0-1023", headOnly: true))
    }

    @Test func rejectsNonLoopbackAndBadMethodsOrPaths() {
        let pl = CastHTTPRequest(method: "GET", path: "/s/abc123/index.m3u8")
        #expect(LocalStreamHTTP.route(pl, peer: "192.168.0.5") == .error(status: 403))
        #expect(LocalStreamHTTP.route(pl, peer: "10.0.0.1") == .error(status: 403))

        let post = CastHTTPRequest(method: "POST", path: "/s/abc123/index.m3u8")
        #expect(LocalStreamHTTP.route(post, peer: "127.0.0.1") == .error(status: 405))

        let badPath = CastHTTPRequest(method: "GET", path: "/s/abc123/other.mp3")
        #expect(LocalStreamHTTP.route(badPath, peer: "127.0.0.1") == .error(status: 404))
    }

    @Test func formatsPlaylistRedirectAndMediaHeaders() {
        let plHead = String(decoding: LocalStreamHTTP.playlistHead(length: 420), as: UTF8.self)
        #expect(plHead.hasPrefix("HTTP/1.1 200 OK\r\n"))
        #expect(plHead.contains("Content-Type: application/vnd.apple.mpegurl\r\n"))
        #expect(plHead.contains("Content-Length: 420\r\n"))

        let redir = String(decoding: LocalStreamHTTP.redirectHead(location: "audio.m4a"), as: UTF8.self)
        #expect(redir.hasPrefix("HTTP/1.1 302 Found\r\n"))
        #expect(redir.contains("Location: audio.m4a\r\n"))

        let partial = LocalStreamHTTP.mediaHead(mime: "audio/mp4", range: .partial(1079...163060), total: 3_866_054)
        #expect(partial.status == 206)
        let partialText = String(decoding: partial.data, as: UTF8.self)
        #expect(partialText.contains("Content-Range: bytes 1079-163060/3866054\r\n"))
        #expect(partialText.contains("Content-Length: 161982\r\n"))

        let oob = LocalStreamHTTP.mediaHead(mime: "audio/mp4", range: .unsatisfiable, total: 1000)
        #expect(oob.status == 416)
    }

    @Test func headerGateWithSmallInitialReadDecidesImmediatelyOnNormalMoovSidx() {
        // ftyp (24) + moov (mvex + mvhd) + sidx, total ~3.8 MB: 4 KiB initialRead decides without waiting for 64 KiB.
        var file: [UInt8] = []
        file += Mp4Bytes.box("ftyp", Array("dash\0\0\0\0iso6mp41".utf8))
        let mvhd = Mp4Bytes.box("mvhd", [0, 0, 0, 0] + Mp4Bytes.be32(0) + Mp4Bytes.be32(0) + Mp4Bytes.be32(44_100) + Mp4Bytes.be32(44_100 * 10) + [UInt8](repeating: 0, count: 80))
        let mvex = Mp4Bytes.box("mvex", Mp4Bytes.box("trex", [UInt8](repeating: 0, count: 24)))
        file += Mp4Bytes.box("moov", mvhd + mvex)
        let sidxBody: [UInt8] = [0, 0, 0, 0] + Mp4Bytes.be32(1) + Mp4Bytes.be32(44_100) + Mp4Bytes.be32(0) + Mp4Bytes.be32(0) + [0, 0]
            + Mp4Bytes.be16(1) + Mp4Bytes.be32(160_000) + Mp4Bytes.be32(44_100 * 10) + Mp4Bytes.be32(0x9000_0000)
        file += Mp4Bytes.box("sidx", sidxBody)
        file += [UInt8](repeating: 0, count: 4096)

        var gate = Mp4HeaderGate(total: 3_866_054, initialRead: 4096)
        #expect(gate.waitingFor == 4096)
        let decided = gate.update(available: 4096) { n in Array(file.prefix(n)) }
        #expect(decided)
        #expect(gate.result?.index?.segments.count == 1)
        #expect(gate.result?.duration == 10.0)
    }
}
