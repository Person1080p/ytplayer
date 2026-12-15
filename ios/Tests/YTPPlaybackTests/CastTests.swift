import Foundation
import Testing
import YTPCore
@testable import YTPPlayback

// MARK: source → cast URL

private func ytAudio(live: Bool = false) -> ResolvedAudio {
    ResolvedAudio(videoId: "dQw4w9WgXcQ", url: URL(string: "https://rr1---sn-x.googlevideo.com/videoplayback?ip=1.2.3.4&itag=140")!,
                  itag: 140, mime: "audio/mp4; codecs=\"mp4a.40.2\"", headers: ["User-Agent": "com.google.ios.youtube", "Cookie": "SID=x"],
                  expiresAt: Date(timeIntervalSince1970: 0), client: .ios, isLive: live,
                  hlsManifestURL: live ? URL(string: "https://manifest.googlevideo.com/live.m3u8") : nil)
}

private let plexItem = LibraryItem(source: .plex, itemId: "42", title: "T", artist: "A")

@Test func castYouTubeIsDirectWithProxyFallback() {
    let plan = CastMediaMapper.plan(for: .youtube(ytAudio()))
    #expect(plan.fetch == .direct(ytAudio().url))
    #expect(plan.contentType == "audio/mp4")
    #expect(!plan.isLive)
    // The fallback goes through the phone with the client's headers, never the cookie.
    #expect(plan.fallback == .proxied(ytAudio().url, headers: ["User-Agent": "com.google.ios.youtube"]))
    #expect(plan.usingFallback()?.fetch == plan.fallback)
    #expect(plan.usingFallback()?.fallback == nil)
}

@Test func castYouTubeLiveUsesHLS() {
    let plan = CastMediaMapper.plan(for: .youtube(ytAudio(live: true)))
    #expect(plan.fetch == .direct(URL(string: "https://manifest.googlevideo.com/live.m3u8")!))
    #expect(plan.contentType == "application/x-mpegURL")
    #expect(plan.isLive)
    #expect(plan.fallback == nil)
}

@Test func castFinishedCacheCopyBehindYouTubeIsServed() {
    let file = URL(fileURLWithPath: "/data/audio-cache/A - B [dQw4w9WgXcQ].m4a")
    let plan = CastMediaMapper.plan(for: .youtube(ytAudio()), localAsset: file)
    #expect(plan.fetch == .servedFile(file))
    #expect(plan.contentType == "audio/mp4")
    #expect(plan.fallback == nil)
}

@Test func castLocalFilesAreServedWithTheirType() {
    let cached = URL(fileURLWithPath: "/c/x.m4a")
    #expect(CastMediaMapper.plan(for: .cachedFile(cached, kbps: 128)).fetch == .servedFile(cached))
    let folder = URL(fileURLWithPath: "/music/Song.flac")
    let item = LibraryItem(source: .local, itemId: "f", title: "T", artist: "A")
    let plan = CastMediaMapper.plan(for: .localFile(folder, item: item))
    #expect(plan.fetch == .servedFile(folder))
    #expect(plan.contentType == "audio/flac")
    // The bytes win over a wrong extension.
    let mislabeled = URL(fileURLWithPath: "/c/y.m4a")
    #expect(CastMediaMapper.plan(for: .cachedFile(mislabeled, kbps: nil), sniffedMIME: "audio/mpeg").contentType == "audio/mpeg")
    #expect(CastMediaMapper.mime(forPath: "/x/a.mp3") == "audio/mpeg")
    #expect(CastMediaMapper.mime(forPath: "/x/noext") == "audio/mp4")
}

@Test func castPlexDirectKeepsTokenInQuery() {
    let url = URL(string: "http://192.168.0.5:32400/library/parts/7/1/file.flac?X-Plex-Token=abc")!
    let stream = LibraryStream(url: url, kbps: 1000, isTranscode: false, headers: ["X-Plex-Token": "abc"])
    let plan = CastMediaMapper.plan(for: .library(stream, item: plexItem))
    #expect(plan.fetch == .direct(url))
    #expect(plan.contentType == "audio/flac")
    #expect(plan.fallback == .proxied(url, headers: ["X-Plex-Token": "abc"]))
}

@Test func castPlexHeaderOnlyTokenMovesIntoQuery() {
    let stream = LibraryStream(url: URL(string: "http://plex.lan:32400/library/parts/7/file.mp3")!, isTranscode: false,
                               headers: ["X-Plex-Token": "tok"])
    let plan = CastMediaMapper.plan(for: .library(stream, item: plexItem))
    #expect(plan.fetch == .direct(URL(string: "http://plex.lan:32400/library/parts/7/file.mp3?X-Plex-Token=tok")!))
    #expect(plan.contentType == "audio/mpeg")
}

@Test func castPlexHLSTranscodeBecomesProgressiveMP3() {
    let s = "http://10.0.0.2:32400/music/:/transcode/universal/start.m3u8?path=%2Flibrary%2Fmetadata%2F42&protocol=hls&musicBitrate=192&X-Plex-Token=t"
    let stream = LibraryStream(url: URL(string: s)!, kbps: 192, isTranscode: true, headers: ["X-Plex-Token": "t"])
    let plan = CastMediaMapper.plan(for: .library(stream, item: plexItem))
    guard case .direct(let url) = plan.fetch else {
        Issue.record("expected a direct URL")
        return
    }
    #expect(url.path.hasSuffix("/transcode/universal/start.mp3"))
    let q = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    #expect(q.first { $0.name == "protocol" }?.value == "http")
    #expect(q.first { $0.name == "X-Plex-Token" }?.value == "t")
    #expect(q.first { $0.name == "path" }?.value == "/library/metadata/42")
    #expect(plan.contentType == "audio/mpeg")
}

@Test func castJellyfinTranscodeIsMP3() {
    let url = URL(string: "http://jf.lan:8096/Audio/9/stream.mp3?audioCodec=mp3&api_key=k")!
    let item = LibraryItem(source: .jellyfin, itemId: "9", title: "T", artist: "A")
    let plan = CastMediaMapper.plan(for: .library(LibraryStream(url: url, kbps: 192, isTranscode: true), item: item))
    #expect(plan.fetch == .direct(url))
    #expect(plan.contentType == "audio/mpeg")
}

// MARK: local server: tokens, peers, ranges

@Test func castTokensAreUnguessableAndScoped() {
    let reg = CastTokenRegistry(random: SeededRandom(seed: 7))
    let file = URL(fileURLWithPath: "/c/a.m4a")
    let path = reg.register(.file(file, mime: "audio/mp4"), name: "A - B.m4a")
    #expect(path.hasPrefix("/cast/"))
    #expect(path.hasSuffix("/A_-_B.m4a"))
    let token = path.split(separator: "/")[1]
    #expect(token.count == 32)
    #expect(reg.resource(forPath: path) == .file(file, mime: "audio/mp4"))
    // The name part doesn't matter, the token does.
    #expect(reg.resource(forPath: "/cast/\(token)/other.mp3") == .file(file, mime: "audio/mp4"))
    #expect(reg.resource(forPath: "/cast/\(String(repeating: "0", count: 32))/a.m4a") == nil)
    #expect(reg.resource(forPath: "/cast/\(token.uppercased())/a.m4a") == nil)
    #expect(reg.resource(forPath: "/c/a.m4a") == nil)
    #expect(reg.resource(forPath: "/") == nil)
    // Two registrations never share a token.
    let second = reg.register(.file(file, mime: "audio/mp4"), name: "a.m4a")
    #expect(second.split(separator: "/")[1] != token)
    // Songs that left the queue lose their URLs.
    reg.retain(onlyPaths: [second])
    #expect(reg.resource(forPath: path) == nil)
    #expect(reg.resource(forPath: second) != nil)
    reg.removeAll()
    #expect(reg.count == 0)
}

@Test func castPeerPolicyIsLANOnly() {
    for ok in ["192.168.1.20", "10.0.0.3", "172.16.5.4", "172.31.255.1", "169.254.3.3", "127.0.0.1", "::1", "fe80::1%en0",
               "fd12:3456::1", "::ffff:192.168.0.9"] {
        #expect(CastPeerPolicy.isLAN(ok), "\(ok)")
    }
    for bad in ["8.8.8.8", "172.32.0.1", "100.64.0.1", "2001:db8::1", "::ffff:8.8.8.8", "example.com", ""] {
        #expect(!CastPeerPolicy.isLAN(bad), "\(bad)")
    }
}

@Test func castRangeResolution() {
    #expect(CastByteRange.resolve(nil, total: 100) == .full)
    #expect(CastByteRange.resolve("bytes=0-", total: 100) == .partial(0...99))
    #expect(CastByteRange.resolve("bytes=10-19", total: 100) == .partial(10...19))
    #expect(CastByteRange.resolve("bytes=90-500", total: 100) == .partial(90...99))
    #expect(CastByteRange.resolve("bytes=-10", total: 100) == .partial(90...99))
    #expect(CastByteRange.resolve("bytes=-500", total: 100) == .partial(0...99))
    #expect(CastByteRange.resolve("bytes=100-", total: 100) == .unsatisfiable)
    #expect(CastByteRange.resolve("bytes=-0", total: 100) == .unsatisfiable)
    #expect(CastByteRange.resolve("bytes=0-1,5-6", total: 100) == .full)
    #expect(CastByteRange.resolve("items=0-1", total: 100) == .full)
    #expect(CastByteRange.resolve("bytes=5-2", total: 100) == .full)
}

@Test func castRouterDecisions() {
    let reg = CastTokenRegistry(random: SeededRandom(seed: 1))
    let file = URL(fileURLWithPath: "/c/a.m4a")
    let path = reg.register(.file(file, mime: "audio/mp4"), name: "a.m4a")
    let size: (URL) -> Int64? = { $0 == file ? 1000 : nil }
    func get(_ p: String, range: String? = nil, method: String = "GET", peer: String = "192.168.0.30") -> CastHTTPDecision {
        CastHTTPRouter.decide(CastHTTPRequest(method: method, path: p, headers: range.map { ["range": $0] } ?? [:]),
                              peer: peer, registry: reg, fileSize: size)
    }
    #expect(get(path) == .file(file, mime: "audio/mp4", range: .full, total: 1000, headOnly: false))
    #expect(get(path, range: "bytes=500-") == .file(file, mime: "audio/mp4", range: .partial(500...999), total: 1000, headOnly: false))
    #expect(get(path, method: "HEAD") == .file(file, mime: "audio/mp4", range: .full, total: 1000, headOnly: true))
    #expect(get(path, method: "POST") == .error(status: 405))
    #expect(get(path, peer: "203.0.113.5") == .error(status: 403))
    #expect(get("/cast/ffffffffffffffffffffffffffffffff/a.m4a") == .error(status: 404))
    // A registered file that disappeared.
    let gone = reg.register(.file(URL(fileURLWithPath: "/c/gone.m4a"), mime: "audio/mp4"), name: "gone.m4a")
    #expect(get(gone) == .error(status: 404))
    let remote = URL(string: "https://rr1.googlevideo.com/videoplayback?x=1")!
    let proxied = reg.register(.proxy(remote, headers: ["User-Agent": "ua"], mime: "audio/mp4"), name: "p.m4a")
    #expect(get(proxied, range: "bytes=0-99") == .proxy(remote, headers: ["User-Agent": "ua"], mime: "audio/mp4", range: "bytes=0-99", headOnly: false))
}

@Test func castResponseHeads() {
    let full = CastHTTPRouter.fileHead(mime: "audio/mp4", range: .full, total: 1000)
    #expect(full.status == 200)
    #expect(full.headers.contains { $0 == ("Content-Length", "1000") })
    #expect(full.headers.contains { $0 == ("Accept-Ranges", "bytes") })
    let part = CastHTTPRouter.fileHead(mime: "audio/mp4", range: .partial(500...999), total: 1000)
    #expect(part.status == 206)
    #expect(part.headers.contains { $0 == ("Content-Length", "500") })
    #expect(part.headers.contains { $0 == ("Content-Range", "bytes 500-999/1000") })
    let bad = CastHTTPRouter.fileHead(mime: "audio/mp4", range: .unsatisfiable, total: 1000)
    #expect(bad.status == 416)
    #expect(bad.headers.contains { $0 == ("Content-Range", "bytes */1000") })
    let head = String(decoding: CastHTTPRouter.head(status: 206, headers: part.headers), as: UTF8.self)
    #expect(head.hasPrefix("HTTP/1.1 206 Partial Content\r\n"))
    #expect(head.hasSuffix("\r\n\r\n"))
}

@Test func castRequestParsing() {
    let raw = "GET /cast/abc/a.m4a?x=1 HTTP/1.1\r\nHost: 192.168.0.2:5000\r\nRange: bytes=0-\r\nUser-Agent: CrKey\r\n\r\n"
    let data = Data(raw.utf8) + Data([1, 2, 3])
    #expect(CastHTTPParser.headEnd(in: data) == raw.utf8.count)
    #expect(CastHTTPParser.headEnd(in: Data("GET / HTTP/1.1\r\nHost: x\r\n".utf8)) == nil)
    let req = CastHTTPParser.parse(Data(raw.utf8))
    #expect(req == CastHTTPRequest(method: "GET", path: "/cast/abc/a.m4a",
                                   headers: ["host": "192.168.0.2:5000", "range": "bytes=0-", "user-agent": "CrKey"]))
    #expect(CastHTTPParser.parse(Data("GARBAGE\r\n\r\n".utf8)) == nil)
    #expect(CastHTTPParser.parse(Data("GET http://evil/ HTTP/1.1\r\n\r\n".utf8)) == nil)
    #expect(CastHTTPParser.parse(Data("GET / HTTP/1.1\r\nNoColon\r\n\r\n".utf8)) == nil)
}

// MARK: local ↔ cast transitions

@Test func castFlowStartAndUserStopResumesLocallyPlaying() {
    var flow = CastSessionFlow()
    #expect(flow.connecting(device: "Living Room").isEmpty)
    #expect(flow.connection == .connecting(device: "Living Room"))
    #expect(!flow.routedToCast)
    #expect(flow.connected(device: "Living Room") == [.switchToCast(device: "Living Room")])
    #expect(flow.routedToCast)
    #expect(flow.deviceName == "Living Room")
    // A repeated connected report (session resumed) doesn't hand off again.
    #expect(flow.connected(device: "Living Room").isEmpty)
    flow.userStop()
    #expect(flow.disconnected() == [.switchToLocal(pause: false)])
    #expect(flow.connection == .idle)
    #expect(!flow.routedToCast)
}

@Test func castFlowLostSessionResumesLocallyPaused() {
    var flow = CastSessionFlow()
    _ = flow.connecting(device: "Kitchen")
    _ = flow.connected(device: "Kitchen")
    #expect(flow.disconnected() == [.switchToLocal(pause: true)])
    // A failed connect never touched the player.
    _ = flow.connecting(device: "Kitchen")
    #expect(flow.disconnected().isEmpty)
    #expect(flow.connection == .idle)
}

@Test func castFlowMovingToAnotherDeviceReloadsThere() {
    var flow = CastSessionFlow()
    _ = flow.connecting(device: "Kitchen")
    _ = flow.connected(device: "Kitchen")
    // The session moved without passing through "disconnected".
    #expect(flow.connected(device: "Bedroom") == [.switchToCast(device: "Bedroom")])
    #expect(flow.deviceName == "Bedroom")
    // Through a disconnect asked for by the user: the phone keeps playing in between, then hands off again.
    flow.userStop()
    _ = flow.connecting(device: "Office")
    #expect(flow.disconnected() == [.switchToLocal(pause: false)])
    #expect(flow.connected(device: "Office") == [.switchToCast(device: "Office")])
}

@Test func castKeepAliveOnlyWhileCastingAndPlaying() {
    #expect(CastSessionFlow.keepAlive(routedToCast: true, playIntent: true))
    #expect(!CastSessionFlow.keepAlive(routedToCast: true, playIntent: false))
    #expect(!CastSessionFlow.keepAlive(routedToCast: false, playIntent: true))
}

@Test func castStatusTrackerLifecycle() {
    var t = CastStatusTracker(contentID: "u1", loadedAt: 0)
    // Still the previous song's status: nothing.
    #expect(t.update(CastReceiverStatus(contentID: "u0", state: .playing, position: 100), wantsPlay: true, now: 1).isEmpty)
    #expect(t.update(CastReceiverStatus(contentID: "u1", state: .buffering, duration: 200), wantsPlay: true, now: 2)
            == [.ready(duration: 200), .waiting])
    #expect(t.update(CastReceiverStatus(contentID: "u1", state: .playing, position: 3), wantsPlay: true, now: 3)
            == [.playing, .time(3)])
    #expect(t.update(CastReceiverStatus(contentID: "u1", state: .playing, position: 4), wantsPlay: true, now: 4) == [.time(4)])
    // Paused from the TV remote while the phone wants play.
    #expect(t.update(CastReceiverStatus(contentID: "u1", state: .paused, position: 5), wantsPlay: true, now: 5)
            == [.paused(byReceiver: true), .time(5)])
    #expect(t.update(CastReceiverStatus(contentID: "u1", state: .idle, idleReason: .finished), wantsPlay: true, now: 6) == [.ended])
    #expect(t.isFinished)
    #expect(t.update(CastReceiverStatus(contentID: "u1", state: .idle, idleReason: .finished), wantsPlay: true, now: 7).isEmpty)
}

@Test func castStatusTrackerFailures() {
    var refused = CastStatusTracker(contentID: "u1", loadedAt: 0)
    #expect(refused.update(CastReceiverStatus(contentID: "u1", state: .idle, idleReason: .error), wantsPlay: true, now: 1)
            == [.failed("The Cast device couldn't play this song")])
    var silent = CastStatusTracker(contentID: "u1", loadedAt: 0)
    #expect(silent.update(nil, wantsPlay: true, now: 10).isEmpty)
    #expect(silent.update(nil, wantsPlay: true, now: CastStatusTracker.loadTimeout + 1) == [.failed("The Cast device didn't start the song")])
    var replaced = CastStatusTracker(contentID: "u1", loadedAt: 0)
    _ = replaced.update(CastReceiverStatus(contentID: "u1", state: .playing), wantsPlay: true, now: 1)
    #expect(replaced.update(CastReceiverStatus(contentID: "other", state: .playing), wantsPlay: true, now: 2) == [.stoppedElsewhere])
}
