import Foundation
import YTPCore

/// InnerTube clients for audio resolution (spec-playback 3.2.1-3.2.2). Values copied from yt-dlp
/// `yt_dlp/extractor/youtube/_base.py` (`INNERTUBE_CLIENTS`, master on 2026-11-30) and verified live from Linux
/// on 2026-11-30 (`YTP_LIVE=1 swift test --filter LiveTests`):
///
/// - VISIONOS 1.02: plain itag-140 URLs, full file served at full speed. Answers "Sign in to confirm you're not a bot"
///   for many videos unless a visitor id is sent (the resolver keeps one; see `InnerTubeStreamResolver`).
///   yt-dlp's default client when no JS runtime is available.
/// - IOS_PRODUCER 0.147.945: plain itag 139/140 URLs (H.264/mp4a only), full file served, no bot check seen.
/// - ANDROID_VR 1.65.10: URLs returned, but googlevideo 403s every range past ~1 MiB (PO token enforced since
///   2026-08). Kept last, behind a one-byte probe past that point (`probeOffset`), so it only plays if YouTube
///   lifts the wall again.
/// - IOS 21.26.4: no direct URLs any more (SABR only), but `hlsManifestUrl` for livestreams. Used for live only.
/// - TV / web clients need the JS player (signature + `n`), which this app doesn't run: not in the ladder.
///
/// When YouTube rotates these, update the versions/UAs here from yt-dlp and re-run the live tests.
public struct PlayerClient: Hashable, Sendable {
    public var kind: InnerTubeClientKind
    public var clientName: String
    public var clientVersion: String
    /// `X-YouTube-Client-Name`.
    public var clientId: Int
    public var userAgent: String
    public var deviceMake: String?
    public var deviceModel: String?
    public var osName: String?
    public var osVersion: String?
    public var androidSdkVersion: Int?
    /// When set, the resolver checks one byte at this offset before trusting the URL (a client whose URLs die
    /// after the first MiB without a PO token). nil = trusted.
    public var probeOffset: Int64?

    public static let host = "https://www.youtube.com"

    public static let visionOS = PlayerClient(
        kind: .visionOS, clientName: "VISIONOS", clientVersion: "1.02", clientId: 101,
        userAgent: "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15",
        deviceMake: "Apple", deviceModel: "RealityDevice17,1", osName: "visionOS", osVersion: "26.5.23O471",
        probeOffset: 1_200_000)

    public static let iosProducer = PlayerClient(
        kind: .iosProducer, clientName: "IOS_PRODUCER", clientVersion: "0.147.945", clientId: 92,
        userAgent: "com.google.ios.youtubeproducer/0.147.945 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)",
        deviceMake: "Apple", deviceModel: "iPhone16,2", osName: "iPhone", osVersion: "18.3.2.22D82")

    public static let androidVR = PlayerClient(
        kind: .androidVR, clientName: "ANDROID_VR", clientVersion: "1.65.10", clientId: 28,
        userAgent: "com.google.android.apps.youtube.vr.oculus/1.65.10 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip",
        deviceMake: "Oculus", deviceModel: "Quest 3", osName: "Android", osVersion: "12L", androidSdkVersion: 32,
        probeOffset: 1_200_000)

    public static let ios = PlayerClient(
        kind: .ios, clientName: "IOS", clientVersion: "21.26.4", clientId: 5,
        userAgent: "com.google.ios.youtube/21.26.4 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)",
        deviceMake: "Apple", deviceModel: "iPhone16,2", osName: "iPhone", osVersion: "18.3.2.22D82")

    /// Default ladder, in order (`IOS_PRODUCER` serves full files; `VISIONOS` and `ANDROID_VR` require byte probes).
    public static let ladder: [PlayerClient] = [.iosProducer, .visionOS, .androidVR]

    public static func forKind(_ kind: InnerTubeClientKind) -> PlayerClient? {
        ([ios] + ladder).first { $0.kind == kind }
    }

    /// `/player` request body.
    public func playerBody(videoId: String, visitorData: String?) -> JSONValue {
        var client: [String: JSONValue] = [
            "clientName": .string(clientName), "clientVersion": .string(clientVersion),
            "userAgent": .string(userAgent), "hl": "en", "gl": "US",
        ]
        if let deviceMake { client["deviceMake"] = .string(deviceMake) }
        if let deviceModel { client["deviceModel"] = .string(deviceModel) }
        if let osName { client["osName"] = .string(osName) }
        if let osVersion { client["osVersion"] = .string(osVersion) }
        if let androidSdkVersion { client["androidSdkVersion"] = .number(Double(androidSdkVersion)) }
        if let visitorData { client["visitorData"] = .string(visitorData) }
        return [
            "context": ["client": .object(client), "user": ["lockedSafetyMode": false]],
            "videoId": .string(videoId),
            "playbackContext": ["contentPlaybackContext": ["html5Preference": "HTML5_PREF_WANTS"]],
            "contentCheckOk": true,
            "racyCheckOk": true,
        ]
    }

    public func playerRequest(videoId: String, visitorData: String?) -> HTTPRequest? {
        guard let url = URL(string: "\(Self.host)/youtubei/v1/player?prettyPrint=false") else { return nil }
        var h = [
            "Content-Type": "application/json",
            "User-Agent": userAgent,
            "X-YouTube-Client-Name": String(clientId),
            "X-YouTube-Client-Version": clientVersion,
            "Origin": Self.host,
        ]
        if let visitorData { h["X-Goog-Visitor-Id"] = visitorData }
        return HTTPRequest(method: .post, url: url, headers: h, body: playerBody(videoId: videoId, visitorData: visitorData).encoded(), timeout: 20)
    }

    /// Headers the CDN gets for this client's URLs (never cookies).
    public var cdnHeaders: [String: String] { ["User-Agent": userAgent] }
}
