#if os(iOS)
import Foundation
import YTPCore

/// Settings → yt-dlp → "Update yt-dlp" (web parity, checklist 91): downloads the latest release's pure-Python
/// zipapp (`yt-dlp` asset) from GitHub, checks it against the release's `SHA2-256SUMS`, and installs it into
/// Application Support. It is used instead of the bundled copy from the next launch.
struct YtDlpUpdater: Sendable {
    enum Outcome: Sendable, Equatable {
        case upToDate(String)
        case installed(String)
    }

    static let latestRelease = URL(string: "https://api.github.com/repos/yt-dlp/yt-dlp/releases/latest")!

    let http: any HTTPTransport
    let engine: YtDlpEngine

    func update() async throws -> Outcome {
        let release = try await get(Self.latestRelease, accept: "application/vnd.github+json", timeout: 20)
        let v = try JSONValue.parse(release.body)
        guard let tag = v["tag_name"]?.stringValue else { throw YTPError.decoding("GitHub release without a tag") }
        let current = await currentVersion()
        if current == tag { return .upToDate(tag) }
        func asset(_ name: String) -> URL? {
            (v["assets"]?.arrayValue ?? []).first { $0["name"]?.stringValue == name }?["browser_download_url"]?
                .stringValue.flatMap(URL.init(string:))
        }
        guard let zipURL = asset("yt-dlp"), let sumsURL = asset("SHA2-256SUMS") else {
            throw YTPError.unavailable("yt-dlp \(tag) has no pure-Python release file")
        }
        let sums = try await get(sumsURL, accept: "*/*", timeout: 20).text
        guard let expected = sums.split(separator: "\n").compactMap({ line -> String? in
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            return parts.count == 2 && parts[1] == "yt-dlp" ? String(parts[0]).lowercased() : nil
        }).first else {
            throw YTPError.unavailable("yt-dlp \(tag): checksum missing")
        }
        let zip = try await get(zipURL, accept: "application/octet-stream", timeout: 180).body
        guard Digest.hex(Digest.sha256(zip)) == expected else {
            throw YTPError.unavailable("yt-dlp \(tag): download checksum mismatch")
        }
        let root = await engine.updateRoot
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("download-\(tag).zip")
        try zip.write(to: file, options: .atomic)
        defer { try? FileManager.default.removeItem(at: file) }
        let version = try await engine.installUpdate(zip: file, tag: tag)
        return .installed(version)
    }

    /// The version that runs now or after the next launch.
    func currentVersion() async -> String? {
        if let pending = await engine.pendingUpdateTag() { return pending }
        if case .ready(let info) = await engine.state { return info.version }
        return YtDlpEngine.bundledVersion
    }

    private func get(_ url: URL, accept: String, timeout: TimeInterval) async throws -> HTTPResponse {
        let resp = try await http.send(HTTPRequest(url: url, headers: ["Accept": accept, "User-Agent": "YTP-iOS"], timeout: timeout))
        guard resp.isSuccess else { throw YTPError.http(status: resp.status, message: "GitHub answered \(resp.status)") }
        return resp
    }
}
#endif
