import Foundation
import Testing
import YTPCore
@testable import YTPYouTube

private func fmt(_ itag: Int, _ mime: String, url: Bool = true, bitrate: Int = 0) -> StreamFormat {
    StreamFormat(itag: itag, mimeType: mime, url: url ? "https://x/\(itag)" : nil, hasSignatureCipher: !url, bitrate: bitrate)
}

private let aacLC = #"audio/mp4; codecs="mp4a.40.2""#
private let heaac = #"audio/mp4; codecs="mp4a.40.5""#
private let opus = #"audio/webm; codecs="opus""#
private let full: [StreamFormat] = [
    fmt(251, opus, bitrate: 160_000), fmt(250, opus), fmt(249, opus), fmt(139, heaac, bitrate: 48_000),
    fmt(140, aacLC, bitrate: 130_000), fmt(141, aacLC, bitrate: 260_000), fmt(137, #"video/mp4; codecs="avc1.640028""#),
    fmt(18, #"video/mp4; codecs="avc1.42001E, mp4a.40.2""#),
]

@Suite struct FormatPickerTests {
    @Test func table() {
        let no141 = full.filter { $0.itag != 141 }
        for b in [nil, 128, 192, 320] as [Int?] {
            #expect(FormatPicker.pick(no141, budgetKbps: b, allowHEAAC: false)?.itag == 140)
        }
        #expect(FormatPicker.pick(full, budgetKbps: nil, allowHEAAC: false)?.itag == 141)
        #expect(FormatPicker.pick(full, budgetKbps: 256, allowHEAAC: false)?.itag == 141)
        #expect(FormatPicker.pick(full, budgetKbps: 192, allowHEAAC: false)?.itag == 140)
        #expect(FormatPicker.pick(full, budgetKbps: 96, allowHEAAC: false)?.itag == 140)
        #expect(FormatPicker.pick(full, budgetKbps: 48, allowHEAAC: false)?.itag == 140)
        #expect(FormatPicker.pick(full, budgetKbps: 96, allowHEAAC: true)?.itag == 139)
        #expect(FormatPicker.pick(full, budgetKbps: 48, allowHEAAC: true)?.itag == 139)
        #expect(FormatPicker.pick(full, budgetKbps: nil, allowHEAAC: true)?.itag == 141)
    }

    @Test func neverWebmOrVideoAndCipherIgnored() {
        #expect(FormatPicker.pick([fmt(251, opus), fmt(137, "video/mp4")], budgetKbps: nil, allowHEAAC: true) == nil)
        #expect(FormatPicker.pick([fmt(140, aacLC, url: false), fmt(251, opus)], budgetKbps: nil, allowHEAAC: false) == nil)
        #expect(FormatPicker.pick([fmt(140, aacLC, url: false), fmt(18, "video/mp4")], budgetKbps: nil, allowHEAAC: false)?.itag == 18)
        // 18 only as last resort.
        #expect(FormatPicker.pick([fmt(18, "video/mp4"), fmt(139, heaac)], budgetKbps: nil, allowHEAAC: false)?.itag == 139)
        // Other AAC by bitrate before 139 at High.
        #expect(FormatPicker.pick([fmt(139, heaac), fmt(256, aacLC, bitrate: 190_000), fmt(258, aacLC, bitrate: 380_000)],
                                  budgetKbps: nil, allowHEAAC: false)?.itag == 258)
    }

    @Test func parsesFormatJSONWithStringNumbers() throws {
        let f = try #require(StreamFormat(json: ["itag": 140, "mimeType": .string(aacLC), "url": "https://u", "bitrate": 130_000,
                                                 "averageBitrate": 129_000, "contentLength": "3449447", "approxDurationMs": "212091",
                                                 "initRange": ["start": "0", "end": "631"], "indexRange": ["start": "632", "end": "927"],
                                                 "loudnessDb": -3.5]))
        #expect(f.contentLength == 3_449_447)
        #expect(f.approxDurationMs == 212_091)
        #expect(f.initRange == 0...631)
        #expect(f.indexRange == 632...927)
        #expect(f.kbps == 129)
        #expect(StreamFormat(json: ["itag": 140, "mimeType": "x", "signatureCipher": "s=1"])?.hasSignatureCipher == true)
    }

    @Test func fixtureFormats() throws {
        let v = try fixture("player_ios.json") // IOS: SABR only, no plain URLs → nothing playable
        let formats = (v.at("streamingData", "adaptiveFormats")?.arrayValue ?? []).compactMap(StreamFormat.init(json:))
        #expect(!formats.isEmpty)
        #expect(FormatPicker.pick(formats, budgetKbps: nil, allowHEAAC: false) == nil)
    }
}

@Suite struct ClassifierTests {
    @Test func phrases() {
        #expect(PlayabilityClassifier.isVideoGone("ERROR: [youtube] abc: Video unavailable. This video has been removed by the uploader"))
        #expect(PlayabilityClassifier.isVideoGone("ERROR: [youtube] abc: Private video. Sign in if you've been granted access"))
        #expect(!PlayabilityClassifier.isVideoGone("HTTP Error 429: Too Many Requests"))
        #expect(!PlayabilityClassifier.isVideoGone("timed out"))
        #expect(!PlayabilityClassifier.isVideoGone("ERROR: [youtube] abc: Video unavailable. This content isn't available, try again later."))
        #expect(!PlayabilityClassifier.isVideoGone("ERROR: [youtube] abc: Sign in to confirm you're not a bot."))
        for p in PlayabilityClassifier.gonePhrases { #expect(PlayabilityClassifier.isVideoGone("x \(p.uppercased()) y"), "\(p)") }
        for p in PlayabilityClassifier.rateLimitedPhrases { #expect(PlayabilityClassifier.isRateLimited("x \(p) y"), "\(p)") }
    }

    @Test func statuses() throws {
        typealias C = PlayabilityClassifier
        #expect(C.classify(status: "OK", reason: nil) == .ok)
        #expect(C.classify(status: "UNPLAYABLE", reason: "Video unavailable. This content isn't available, try again later.")
                == .rateLimited("Video unavailable. This content isn't available, try again later."))
        #expect(C.classify(status: "LOGIN_REQUIRED", reason: "Sign in to confirm you’re not a bot") == .botCheck("Sign in to confirm you’re not a bot"))
        #expect(C.classify(status: "LOGIN_REQUIRED", reason: "Private video") == .videoGone("Private video"))
        #expect(C.classify(status: "LOGIN_REQUIRED", reason: "Sign in to confirm your age") == .botCheck("Sign in to confirm your age").self
                || C.classify(status: "LOGIN_REQUIRED", reason: "Sign in to confirm your age") == .loginRequired("Sign in to confirm your age"))
        #expect(C.classify(status: "AGE_VERIFICATION_REQUIRED", reason: "This video may be inappropriate for some users.")
                == .loginRequired("This video may be inappropriate for some users."))
        #expect(C.classify(status: "ERROR", reason: "This video has been removed by the uploader") == .videoGone("This video has been removed by the uploader"))
        #expect(C.classify(status: "UNPLAYABLE", reason: "The uploader has not made this video available in your country")
                == .unplayable("The uploader has not made this video available in your country")
                || C.classify(status: "UNPLAYABLE", reason: "This video is not available in your country") == .videoGone("This video is not available in your country"))
        #expect(C.classify(status: "LIVE_STREAM_OFFLINE", reason: "Premieres soon") == .notLive("Premieres soon"))
        #expect(C.classify(try fixture("player_bot_check.json")) == .botCheck("Sign in to confirm you’re not a bot"))
    }
}

/// Answers `/player` per client name with scripted JSON.
private func playerTransport(_ answer: @escaping @Sendable (String, JSONValue, HTTPRequest) -> HTTPResponse) -> RecordingTransport {
    RecordingTransport { r, _ in
        let b = bodyJSON(r)
        return answer(b.at("context", "client", "clientName")?.stringValue ?? "", b, r)
    }
}

private func okPlayer(_ itags: [Int] = [140, 251], expire: Int = 1_700_020_000) -> HTTPResponse {
    json([
        "playabilityStatus": ["status": "OK"],
        "responseContext": ["visitorData": "VIS"],
        "videoDetails": ["videoId": "abcdefghijk", "title": "Song", "author": "Band - Topic", "lengthSeconds": "200",
                         "thumbnail": ["thumbnails": [["url": "https://i.ytimg.com/a.jpg"]]]],
        "streamingData": ["adaptiveFormats": .array(itags.map { itag in
            ["itag": .number(Double(itag)), "mimeType": .string(itag == 251 ? opus : aacLC),
             "url": .string("https://rr1.googlevideo.com/videoplayback?expire=\(expire)&itag=\(itag)"),
             "bitrate": 130_000, "contentLength": "3200000", "approxDurationMs": "200100"]
        })],
    ])
}

private func status(_ s: String, _ reason: String) -> HTTPResponse {
    json(["playabilityStatus": ["status": .string(s), "reason": .string(reason)], "responseContext": ["visitorData": "VIS"]])
}

@Suite struct ResolverTests {
    func resolver(_ t: RecordingTransport, _ env: Env = Env()) -> InnerTubeStreamResolver {
        InnerTubeStreamResolver(http: t, settings: env.settings, clock: env.clock, random: SeededRandom(seed: 1))
    }

    @Test func firstClientResolves() async throws {
        let env = Env()
        env.settings.set(InnerTubeStreamResolver.visitorKey, "KNOWN")
        let t = playerTransport { _, _, _ in okPlayer() }
        let r = try await resolver(t, env).resolve(videoId: "abcdefghijk", level: .high, options: .default)
        #expect(r.itag == 140)
        #expect(r.client == .iosProducer)
        #expect(r.artist == "Band" && r.title == "Song")
        #expect(r.contentLength == 3_200_000)
        #expect(r.durationSeconds == 200.1)
        #expect(r.expiresAt == Date(timeIntervalSince1970: 1_700_020_000 - 300))
        #expect(r.headers["User-Agent"] == PlayerClient.iosProducer.userAgent)
        #expect(r.headers["Cookie"] == nil && r.headers["cookie"] == nil)
        let req = try #require(t.requests.first)
        #expect(req.url.absoluteString == "https://www.youtube.com/youtubei/v1/player?prettyPrint=false")
        #expect(req.headers["X-YouTube-Client-Name"] == "92")
        #expect(req.headers["X-Goog-Visitor-Id"] == "KNOWN")
        #expect(bodyJSON(req).at("context", "client", "visitorData") == "KNOWN")
        #expect(env.settings.string(SettingsKey.ytResolverLastClient) == "IOS_PRODUCER")
    }

    @Test func ladderOrderAndStartAfter() async throws {
        let env = Env()
        let t = playerTransport { name, _, _ in name == "ANDROID_VR" ? okPlayer() : status("UNPLAYABLE", "Something odd") }
        let r = try await resolver(t, env).resolve(videoId: "abcdefghijk", level: .high, options: .default)
        #expect(r.client == .androidVR)
        #expect(t.requests.filter { $0.method == .post }.map { bodyJSON($0).at("context", "client", "clientName")?.stringValue ?? "" } == ["IOS_PRODUCER", "VISIONOS", "ANDROID_VR"])
        #expect(t.requests.last?.headers["Range"] == "bytes=1200000-1200000") // ANDROID_VR byte probe
        // The last working client goes first next time; startAfter skips past it.
        let res = resolver(t, env)
        #expect(res.clientOrder(startAfter: nil).map(\.kind) == [.androidVR, .iosProducer, .visionOS])
        #expect(res.clientOrder(startAfter: .androidVR).map(\.kind) == [.iosProducer, .visionOS])
        #expect(res.clientOrder(startAfter: .iosProducer).map(\.kind) == [.visionOS, .androidVR])
    }

    @Test func androidVRNeedsByteProbe() async throws {
        let env = Env()
        env.settings.set(InnerTubeStreamResolver.visitorKey, "V")
        let t = RecordingTransport { r, _ in
            if r.url.host?.hasSuffix("googlevideo.com") == true {
                #expect(r.headers["Range"] == "bytes=1200000-1200000")
                return HTTPResponse(status: 403)
            }
            let name = bodyJSON(r).at("context", "client", "clientName")?.stringValue
            return name == "ANDROID_VR" ? okPlayer() : status("UNPLAYABLE", "odd")
        }
        await #expect(throws: YTPError.urlRejected("YouTube refused this song's audio file (ANDROID_VR)")) {
            try await resolver(t, env).resolve(videoId: "abcdefghijk", level: .high, options: .default)
        }
        #expect(t.count == 4)
        #expect(env.settings.string(SettingsKey.ytResolverLastClient) == nil)
    }

    @Test func botCheckRetriesWithAssignedVisitor() async throws {
        let env = Env()
        let t = playerTransport { _, body, _ in
            body.at("context", "client", "visitorData") == nil ? status("LOGIN_REQUIRED", "Sign in to confirm you’re not a bot") : okPlayer()
        }
        let r = try await resolver(t, env).resolve(videoId: "abcdefghijk", level: .high, options: .default)
        #expect(r.client == .iosProducer)
        #expect(t.count == 2)
        #expect(env.settings.string(InnerTubeStreamResolver.visitorKey) == "VIS")
    }

    @Test func allBotChecksAreRateLimitAndTripGate() async throws {
        let env = Env()
        env.settings.set(InnerTubeStreamResolver.visitorKey, "V")
        let t = playerTransport { _, _, _ in status("LOGIN_REQUIRED", "Sign in to confirm you’re not a bot") }
        let res = resolver(t, env)
        await #expect(throws: YTPError.rateLimited(PlayabilityClassifier.rateLimitedMessage)) {
            try await res.resolve(videoId: "abcdefghijk", level: .high, options: .default)
        }
        #expect(t.count == 3)
        // Gate is closed for 30 s: no request at all.
        await #expect(throws: YTPError.self) { try await res.resolve(videoId: "bbbbbbbbbbb", level: .high, options: .default) }
        #expect(t.count == 3)
        env.clock.advance(31)
        await #expect(throws: YTPError.self) { try await res.resolve(videoId: "bbbbbbbbbbb", level: .high, options: .default) }
        #expect(t.count == 6)
        #expect(await res.gate.pausedUntil == env.clock.now().addingTimeInterval(120))
    }

    @Test func stopsOnVideoGoneAndRateLimit() async throws {
        let env = Env()
        env.settings.set(InnerTubeStreamResolver.visitorKey, "V")
        let gone = playerTransport { _, _, _ in status("ERROR", "This video has been removed by the uploader") }
        await #expect(throws: YTPError.videoGone(PlayabilityClassifier.videoGoneMessage)) {
            try await resolver(gone, env).resolve(videoId: "abcdefghijk", level: .high, options: .default)
        }
        #expect(gone.count == 1)

        let limited = playerTransport { _, _, _ in HTTPResponse(status: 429) }
        await #expect(throws: YTPError.rateLimited(PlayabilityClassifier.rateLimitedMessage)) {
            try await resolver(limited, env).resolve(videoId: "abcdefghijk", level: .high, options: .default)
        }
        #expect(limited.count == 1)

        let later = playerTransport { _, _, _ in status("UNPLAYABLE", "Video unavailable. This content isn't available, try again later.") }
        await #expect(throws: YTPError.rateLimited(PlayabilityClassifier.rateLimitedMessage)) {
            try await resolver(later, env).resolve(videoId: "abcdefghijk", level: .high, options: .default)
        }
        #expect(later.count == 1)
    }

    @Test func noUsableFormatTriesNextClient() async throws {
        let env = Env()
        env.settings.set(InnerTubeStreamResolver.visitorKey, "V")
        let t = RecordingTransport { r, _ in
            if r.url.host?.hasSuffix("googlevideo.com") == true { return HTTPResponse(status: 206) }
            let name = bodyJSON(r).at("context", "client", "clientName")?.stringValue ?? ""
            return name == "IOS_PRODUCER" ? okPlayer([251]) : okPlayer([140, 139])
        }
        let r = try await resolver(t, env).resolve(videoId: "abcdefghijk", level: .medium, options: .default)
        #expect(r.client == .visionOS)
        #expect(r.itag == 140)
        env.settings.set(SettingsKey.deviceAllowHEAAC, bool: true)
        let r2 = try await resolver(t, env).resolve(videoId: "abcdefghijk", level: .low, options: .default)
        #expect(r2.itag == 139)
    }

    @Test func visionOSNeedsByteProbe() async throws {
        let env = Env()
        env.settings.set(InnerTubeStreamResolver.visitorKey, "V")
        let t = RecordingTransport { r, _ in
            if r.url.host?.hasSuffix("googlevideo.com") == true {
                #expect(r.headers["Range"] == "bytes=1200000-1200000")
                return HTTPResponse(status: 403)
            }
            let name = bodyJSON(r).at("context", "client", "clientName")?.stringValue
            return name == "VISIONOS" ? okPlayer() : status("UNPLAYABLE", "odd")
        }
        await #expect(throws: YTPError.self) {
            try await resolver(t, env).resolve(videoId: "abcdefghijk", level: .high, options: .default)
        }
        #expect(env.settings.string(SettingsKey.ytResolverLastClient) == nil)
    }

    @Test func cacheHitExpiryAndInvalidate() async throws {
        let env = Env()
        env.settings.set(InnerTubeStreamResolver.visitorKey, "V")
        let t = playerTransport { _, _, _ in okPlayer(expire: 1_700_000_000 + 3600) }
        let res = resolver(t, env)
        _ = try await res.resolve(videoId: "abcdefghijk", level: .high, options: .default)
        _ = try await res.resolve(videoId: "abcdefghijk", level: .high, options: .default)
        #expect(t.count == 1)
        _ = try await res.resolve(videoId: "abcdefghijk", level: .high, options: ResolveOptions(bypassCache: true))
        #expect(t.count == 2)
        env.clock.advance(3600 - 300 + 1) // past expire − 5 min
        _ = try await res.resolve(videoId: "abcdefghijk", level: .high, options: .default)
        #expect(t.count == 3)
        await res.invalidate(videoId: "abcdefghijk")
        _ = try await res.resolve(videoId: "abcdefghijk", level: .high, options: .default)
        #expect(t.count == 4)
    }

    @Test func singleFlight() async throws {
        let env = Env()
        env.settings.set(InnerTubeStreamResolver.visitorKey, "V")
        let t = RecordingTransport { _, _ in
            try await Task.sleep(nanoseconds: 50_000_000)
            return okPlayer()
        }
        let res = resolver(t, env)
        async let a = res.resolve(videoId: "abcdefghijk", level: .high, options: .default)
        async let b = res.resolve(videoId: "abcdefghijk", level: .high, options: .default)
        let (x, y) = try await (a, b)
        #expect(x == y)
        #expect(t.count == 1)
    }

    @Test func livestreamUsesHLS() async throws {
        let env = Env()
        env.settings.set(InnerTubeStreamResolver.visitorKey, "V")
        let t = playerTransport { name, _, _ in
            var v: [String: JSONValue] = ["playabilityStatus": ["status": "OK"], "videoDetails": ["title": "Radio", "isLive": true]]
            if name == "IOS" { v["streamingData"] = ["hlsManifestUrl": "https://manifest.googlevideo.com/api/manifest/hls_variant/expire/1700050000/x/index.m3u8"] }
            return json(.object(v))
        }
        let r = try await resolver(t, env).resolve(videoId: "abcdefghijk", level: .high, options: .default)
        #expect(r.isLive)
        #expect(r.client == .ios)
        #expect(r.hlsManifestURL?.absoluteString.hasSuffix("index.m3u8") == true)
        #expect(r.expiresAt == Date(timeIntervalSince1970: 1_700_050_000 - 300))
    }

    @Test func livestreamExtractsAudioOnlyHLSVariant() async throws {
        let env = Env()
        env.settings.set(InnerTubeStreamResolver.visitorKey, "V")
        let masterURL = "https://manifest.googlevideo.com/api/manifest/hls_variant/expire/1700050000/x/index.m3u8"
        let audio233 = "https://manifest.googlevideo.com/api/manifest/hls_playlist/itag/233/index.m3u8"
        let audio234 = "https://manifest.googlevideo.com/api/manifest/hls_playlist/itag/234/index.m3u8"
        let manifest = """
        #EXTM3U
        #EXT-X-INDEPENDENT-SEGMENTS
        #EXT-X-MEDIA:URI="\(audio233)",TYPE=AUDIO,GROUP-ID="233",NAME="Default",DEFAULT=YES
        #EXT-X-MEDIA:URI="\(audio234)",TYPE=AUDIO,GROUP-ID="234",NAME="Default",DEFAULT=YES
        #EXT-X-STREAM-INF:BANDWIDTH=507418,CODECS="avc1.4D4015,mp4a.40.2",AUDIO="234"
        https://manifest.googlevideo.com/api/manifest/hls_playlist/itag/229/index.m3u8
        """
        let t = RecordingTransport { r, _ in
            if r.url.absoluteString == masterURL {
                return HTTPResponse(status: 200, body: Data(manifest.utf8))
            }
            let name = bodyJSON(r).at("context", "client", "clientName")?.stringValue ?? ""
            var v: [String: JSONValue] = ["playabilityStatus": ["status": "OK"], "videoDetails": ["title": "Miku Station", "isLive": true]]
            if name == "VISIONOS" { v["streamingData"] = ["hlsManifestUrl": .string(masterURL)] }
            return json(.object(v))
        }
        let r = try await resolver(t, env).resolve(videoId: "abcdefghijk", level: .high, options: .default)
        #expect(r.isLive)
        #expect(r.client == .visionOS)
        #expect(r.itag == 234)
        #expect(r.kbps == 128)
        #expect(r.hlsManifestURL?.absoluteString == audio234)

        // Low + HE-AAC prefers 233 (48 kbps).
        let lowPicked = InnerTubeStreamResolver.pickAudioHLSPlaylist(from: manifest, preferLow: true)
        #expect(lowPicked?.itag == 233)
        #expect(lowPicked?.kbps == 48)
        #expect(lowPicked?.url.absoluteString == audio233)
        #expect(InnerTubeStreamResolver.pickAudioHLSPlaylist(from: "<html>not hls</html>") == nil)
    }

    @Test func rejectsNonYouTubeIds() async {
        let res = resolver(RecordingTransport { _, _ in okPlayer() })
        await #expect(throws: YTPError.self) { try await res.resolve(videoId: "song_0123456789abcdef", level: .high, options: .default) }
    }
}
