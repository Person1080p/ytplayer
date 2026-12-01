#if os(iOS)
import Foundation
import YTPCore

/// yt-dlp on the phone: owns the driver's configuration and state in Application Support, starts the embedded
/// Python lazily on the first resolve, and installs downloaded updates.
///
/// Application Support/YTP/yt-dlp/
///   cache/               yt-dlp's cache dir (player/visitor data it caches between runs)
///   cookies.txt          yt-dlp's cookie jar: only its own anonymous visitor cookies (VISITOR_INFO1_LIVE, YSC, …);
///                        Google sign-in cookies are never given to it (the InnerTube resolver never sends them for
///                        audio either, ARCHITECTURE §9.7)
///   update/<tag>/yt_dlp/ a downloaded release (Settings → Update yt-dlp)
///   update/current       the tag of the update to use; read once at Python start-up, so it applies on next launch
actor YtDlpEngine {
    static let shared = YtDlpEngine(directory: AppPaths.defaultBase().appendingPathComponent("yt-dlp", isDirectory: true))

    struct Info: Sendable, Hashable {
        var version: String?
        var python: String?
        /// True when the running yt_dlp package is a downloaded update.
        var updated: Bool
    }

    enum State: Sendable {
        case idle
        case ready(Info)
        case failed(String)
    }

    let directory: URL
    private(set) var state: State = .idle
    private var loading: Task<Info, Error>?

    init(directory: URL) {
        self.directory = directory
    }

    var cacheDirectory: URL { directory.appendingPathComponent("cache", isDirectory: true) }
    var cookieFile: URL { directory.appendingPathComponent("cookies.txt") }
    var updateRoot: URL { directory.appendingPathComponent("update", isDirectory: true) }
    var currentMarker: URL { updateRoot.appendingPathComponent("current") }

    /// Tag of the installed update that the next launch will use (nil = bundled copy).
    func pendingUpdateTag() -> String? {
        guard let s = try? String(contentsOf: currentMarker, encoding: .utf8) else { return nil }
        let tag = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return tag.isEmpty ? nil : tag
    }

    /// The yt-dlp version shipped in this build (written by scripts/repack_ipa.py), without starting Python.
    nonisolated static var bundledVersion: String? {
        let url = PythonRuntime.appDirectory.appendingPathComponent("ytp_versions.json")
        guard let data = try? Data(contentsOf: url), let v = try? JSONValue.parse(data) else { return nil }
        return v["yt_dlp"]?.stringValue
    }

    nonisolated static var isBundled: Bool { PythonRuntime.isBundled }

    /// Starts Python and the driver once. Throws `PythonRuntime.LoadError` when this build can't run yt-dlp.
    func ensureReady() async throws -> Info {
        switch state {
        case .ready(let info): return info
        case .failed(let message): throw PythonRuntime.LoadError(description: message)
        case .idle: break
        }
        if let loading { return try await loading.value }
        let task = Task { try await self.start() }
        loading = task
        defer { loading = nil }
        do {
            let info = try await task.value
            state = .ready(info)
            return info
        } catch {
            state = .failed(String(describing: error))
            throw error
        }
    }

    private func start() async throws -> Info {
        let fm = FileManager.default
        try? fm.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        var excluded = directory
        var rv = URLResourceValues()
        rv.isExcludedFromBackup = true
        try? excluded.setResourceValues(rv)

        var updateDir: String?
        if let tag = pendingUpdateTag() {
            let dir = updateRoot.appendingPathComponent(tag, isDirectory: true)
            if fm.fileExists(atPath: dir.appendingPathComponent("yt_dlp/__init__.py").path) { updateDir = dir.path }
        }
        let ca = PythonRuntime.appDirectory.appendingPathComponent("certifi/cacert.pem").path
        try await PythonRuntime.shared.load(
            extraPath: [],
            environment: ["SSL_CERT_FILE": ca]
        )
        var config: [String: JSONValue] = [
            "cache_dir": .string(cacheDirectory.path),
            "cookie_file": .string(cookieFile.path),
            "ca_file": .string(ca),
            "clients": ["visionos", "ios_producer"],
        ]
        if let updateDir { config["update_dir"] = .string(updateDir) }
        let out = try await PythonRuntime.shared.call("setup", [String(decoding: JSONValue.object(config).encoded(), as: UTF8.self)])
        let v = try JSONValue.parse(Data(out.utf8))
        guard v["ok"]?.boolValue == true else {
            throw PythonRuntime.LoadError(description: v["error"]?.stringValue ?? "yt-dlp failed to load")
        }
        if let err = v["update_error"]?.stringValue {
            // A broken update: forget it so the next launch doesn't try again; the bundled copy is running.
            Log.warn("yt-dlp update failed to import, using the bundled copy: \(err)")
            try? fm.removeItem(at: currentMarker)
        }
        let info = Info(version: v["version"]?.stringValue, python: v["python"]?.stringValue,
                        updated: v["updated"]?.boolValue ?? false)
        Log.info("yt-dlp \(info.version ?? "?") on Python \(info.python ?? "?")\(info.updated ? " (updated)" : "")")
        return info
    }

    /// One `ytp_ytdlp.resolve` call. Returns the driver's JSON object (see Python/app/ytp_ytdlp.py).
    func resolve(videoId: String, format: String, fresh: Bool) async throws -> JSONValue {
        _ = try await ensureReady()
        let opts: JSONValue = ["format": .string(format), "fresh": .bool(fresh)]
        let out = try await PythonRuntime.shared.call("resolve", [videoId, String(decoding: opts.encoded(), as: UTF8.self)])
        return try JSONValue.parse(Data(out.utf8))
    }

    /// Extracts a downloaded (checksum-verified) release zipapp into update/<tag>/ and marks it current.
    /// Returns the version read from the package. Applies on the next launch.
    func installUpdate(zip: URL, tag: String) async throws -> String {
        guard tag.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil else {
            throw YTPError.badRequest("unexpected yt-dlp release tag \(tag)")
        }
        _ = try await ensureReady()
        let fm = FileManager.default
        try fm.createDirectory(at: updateRoot, withIntermediateDirectories: true)
        let dest = updateRoot.appendingPathComponent(tag, isDirectory: true)
        let out = try await PythonRuntime.shared.call("install_update", [zip.path, dest.path])
        let v = try JSONValue.parse(Data(out.utf8))
        guard v["ok"]?.boolValue == true, let version = v["version"]?.stringValue else {
            throw YTPError.unavailable("Couldn't install yt-dlp \(tag): \(v["error"]?.stringValue ?? "unknown error")")
        }
        try Data(tag.utf8).write(to: currentMarker, options: .atomic)
        // Drop older downloaded versions (keep the new one and whatever is running now).
        let running: String? = { if case .ready(let i) = state, i.updated { return i.version }; return nil }()
        for name in (try? fm.contentsOfDirectory(atPath: updateRoot.path)) ?? []
        where name != tag && name != "current" && name != running {
            try? fm.removeItem(at: updateRoot.appendingPathComponent(name))
        }
        return version
    }

    /// Removes the downloaded update; the bundled copy is used from the next launch.
    func removeUpdate() {
        try? FileManager.default.removeItem(at: currentMarker)
    }
}
#endif
