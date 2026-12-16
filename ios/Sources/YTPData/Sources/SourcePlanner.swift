import Foundation
import YTPCore

/// `SourcePlanning` (spec-server 8.3, `local` included on device).
public final class SourcePlanner: SourcePlanning, Sendable {
    let settings: any KeyValueStore
    let plex: PlexClient
    let jellyfin: JellyfinClient
    let folder: FolderLibrary

    public init(settings: any KeyValueStore, plex: PlexClient, jellyfin: JellyfinClient, folder: FolderLibrary) {
        self.settings = settings; self.plex = plex; self.jellyfin = jellyfin; self.folder = folder
    }

    /// The sources to try: the library a source-only song belongs to first (even when off), then the on-list entries
    /// that are usable. Source-only songs never go to YouTube.
    public static func plan(own: SourceId?, order: [SourceId], ready: Set<SourceId>) -> [SourceId] {
        var out: [SourceId] = own.map { [$0] } ?? []
        for s in order {
            let usable = s == .youtube || ready.contains(s)
            if usable && !out.contains(s) && !(own != nil && s == .youtube) { out.append(s) }
        }
        return out
    }

    /// "A", "A or B", "A, B or C".
    public static func message(tried: [SourceId]) -> String {
        if tried.isEmpty { return "No audio source is on. Turn one on in Settings → Audio sources." }
        let labels = tried.map(\.notFoundLabel)
        if labels.count == 1 { return "Not found in \(labels[0])" }
        return "Not found in \(labels.dropLast().joined(separator: ", ")) or \(labels[labels.count - 1])"
    }

    func order() -> [SourceId] {
        SourceList.parse(stored: settings.string(SettingsKey.sources), preferPlex: settings.string(SourceList.legacyPreferPlex))
            .filter(\.on).map(\.id)
    }

    func ready() async -> Set<SourceId> {
        var r = Set<SourceId>()
        if plex.isConfigured() { r.insert(.plex) }
        if jellyfin.isConfigured() { r.insert(.jellyfin) }
        if await folder.isReady() { r.insert(.local) }
        return r
    }

    public func plan(for videoId: String) async -> [SourceId] {
        Self.plan(own: MediaID.ownLibrary(videoId)?.sourceId, order: order(), ready: await ready())
    }

    /// Ready library sources that are on, in priority order (no YouTube).
    func libraries() async -> [LibrarySourceId] {
        let ids = Self.plan(own: nil, order: order(), ready: await ready())
        return ids.compactMap { s in LibrarySourceId.allCases.first { $0.sourceId == s } }
    }

    public func notFoundMessage(tried: [SourceId]) -> String { Self.message(tried: tried) }
}

/// `search_library`, `best_match` and `random_tracks` across the libraries that are on (spec-server 8.5).
public final class LibraryHub: Sendable {
    let planner: SourcePlanner
    let plex: PlexClient
    let jellyfin: JellyfinClient
    let folder: FolderLibrary
    let tracks: any TrackStore
    let db: SQLiteDatabase

    init(planner: SourcePlanner, plex: PlexClient, jellyfin: JellyfinClient, folder: FolderLibrary, tracks: any TrackStore, db: SQLiteDatabase) {
        self.planner = planner; self.plex = plex; self.jellyfin = jellyfin; self.folder = folder; self.tracks = tracks; self.db = db
    }

    func source(_ id: LibrarySourceId) -> any LibrarySource {
        switch id {
        case .plex: return plex
        case .jellyfin: return jellyfin
        case .local: return folder
        }
    }

    /// Songs from every library that's on, in priority order, deduped by name key; every word typed must be contained.
    public func searchLibrary(_ query: String, limit: Int) async -> [Track] {
        let words = Matching.normalize(query).split(separator: " ").map(String.init)
        guard !words.isEmpty else { return [] }
        let libs = await planner.libraries()
        let results: [[LibraryItem]] = await withTaskGroup(of: (Int, [LibraryItem]).self) { group in
            for (i, l) in libs.enumerated() {
                group.addTask {
                    switch l {
                    case .plex: return (i, (try? await self.plex.rawSearch(query, limit: 15)) ?? [])
                    case .jellyfin: return (i, (try? await self.jellyfin.rawSearch(query, limit: 25)) ?? [])
                    case .local:
                        let found = (try? await self.folder.search(query, limit: 50)) ?? []
                        return (i, found.compactMap { t in self.folder.row(id: t.videoId).map(FolderLibrary.item) })
                    }
                }
            }
            var arr = [[LibraryItem]](repeating: [], count: libs.count)
            for await (i, items) in group { arr[i] = items }
            return arr
        }
        var seen = Set<String>()
        var out: [Track] = []
        for items in results {
            for it in items {
                let hay = Matching.normalize("\(it.artist) \(it.albumArtist ?? "") \(it.title) \(it.album ?? "")")
                let t = it.track
                if words.allSatisfy({ hay.contains($0) }) && seen.insert(Matching.nameKey(artist: t.artist, title: t.title)).inserted { out.append(t) }
            }
        }
        out = Array(out.prefix(limit))
        tracks.upsert(out)
        return out
    }

    /// The library copy of a song known only by its tags: the best match in the first library that has one (saved).
    public func bestMatch(_ want: Track) async -> Track? {
        for l in await planner.libraries() {
            let found: Track?
            switch l {
            case .plex: found = ((try? await plex.candidates(want))?.first { $0.score >= Matching.matchThreshold })?.item.track
            case .jellyfin: found = ((try? await jellyfin.candidates(want))?.first { $0.score >= Matching.matchThreshold })?.item.track
            case .local: found = folder.candidates(want).first { $0.score >= Matching.matchThreshold }.map { FolderLibrary.track($0.row) }
            }
            if let found { tracks.upsert([found]); return found }
        }
        return nil
    }

    /// Random songs of a library: Plex/Jellyfin songs the app already knows (no request), folder rows for local.
    public func randomTracks(_ source: LibrarySourceId, _ n: Int) -> [Track] {
        switch source {
        case .local: return folder.randomRows(n).map(FolderLibrary.track)
        case .plex, .jellyfin:
            let prefix = source == .plex ? MediaID.plexPrefix : MediaID.jellyfinPrefix
            let rows = (try? db.query("SELECT video_id,title,artist,album,duration,thumbnail FROM tracks WHERE substr(video_id,1,length(?1)) = ?1 ORDER BY RANDOM() LIMIT ?2", [prefix, n])) ?? []
            return rows.compactMap { TrackRepository.track(from: $0) }
        }
    }
}

/// `ArtworkResolving` for pseudo URLs (spec-server 8.4).
public final class ArtworkResolver: ArtworkResolving, @unchecked Sendable {
    public static let customPrefix = "ytp-custom://"

    let settings: any KeyValueStore
    let secrets: any SecretStore
    private let lock = NSLock()
    private var folderArt: URL?
    private var customArt: URL?

    /// Album-cover lookup behind the thumbnail (nil in tests that only need the pseudo URLs).
    public let service: ArtworkService?

    public init(settings: any KeyValueStore, secrets: any SecretStore, service: ArtworkService? = nil) {
        self.settings = settings; self.secrets = secrets; self.service = service
    }

    /// The looked-up cover for a track if one is already cached (instant), else nil: show the thumbnail.
    public func cachedCover(for track: Track) -> String? { service?.cached(for: track) }

    /// Looks the cover up (per-track override, cache, then the provider walk). nil = keep the thumbnail.
    public func betterCover(for track: Track, priority: ArtworkPriority = .low) async -> String? {
        await service?.resolve(track, priority: priority)
    }

    public func prefetchCover(_ track: Track) { service?.prefetch(track) }

    /// Where agent B's scanner writes `<id>.jpg` cover files for `ytp-folder://<id>` (optional wiring).
    public func setFolderArtDirectory(_ url: URL?) { lock.withLock { folderArt = url } }

    /// Where user-chosen Photos covers are written as JPEG files for `ytp-custom://<filename>`.
    public func setCustomArtDirectory(_ url: URL?) { lock.withLock { customArt = url } }

    public func customArtDirectory() -> URL? { lock.withLock { customArt } }

    // MARK: Manual overrides & search

    public func override(for videoId: String) -> ArtworkOverride? {
        service?.override(for: videoId)
    }

    public func currentInfo(for track: Track) -> ArtworkCurrentInfo {
        service?.currentInfo(for: track) ?? ArtworkCurrentInfo(url: track.thumbnail, sourceLabel: "Original thumbnail",
                                                               isOverridden: false, isOriginalOverride: false)
    }

    public func setOverride(for videoId: String, url: String?, source: String) {
        let previous = service?.override(for: videoId)?.url
        service?.setOverride(for: videoId, url: url, source: source)
        cleanupCustomFileIfUnused(previous, replacingWith: url)
    }

    public func setOriginalOverride(for videoId: String) {
        setOverride(for: videoId, url: nil, source: ArtworkOverride.originalSource)
    }

    public func resetOverride(for track: Track) {
        let previous = service?.override(for: track.videoId)?.url
        service?.resetOverride(for: track)
        cleanupCustomFileIfUnused(previous, replacingWith: nil)
    }

    /// Saves JPEG bytes into `custom-art/` and records a `"photo"` override for `videoId`. Returns `ytp-custom://<filename>`.
    @discardableResult
    public func setCustomPhoto(_ jpegData: Data, for videoId: String) throws -> String {
        let pseudoURL = try saveCustomPhoto(jpegData, for: videoId)
        setOverride(for: videoId, url: pseudoURL, source: ArtworkOverride.photoSource)
        return pseudoURL
    }

    /// Writes JPEG bytes into `custom-art/` and returns its `ytp-custom://<filename>` pseudo URL.
    public func saveCustomPhoto(_ jpegData: Data, for videoId: String) throws -> String {
        guard let dir = lock.withLock({ customArt }) else {
            throw YTPError.notConfigured("Custom artwork directory is not configured")
        }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let safe = String(videoId.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : "_" }.prefix(40))
        let name = "\(safe.isEmpty ? "art" : safe)-\(UUID().uuidString.prefix(8).lowercased()).jpg"
        let file = dir.appendingPathComponent(name)
        try jpegData.write(to: file, options: .atomic)
        return Self.customPrefix + name
    }

    public func searchCandidates(query: String, track: Track? = nil, perProviderLimit: Int = 8) async -> [ArtworkCandidate] {
        await service?.searchCandidates(query: query, track: track, perProviderLimit: perProviderLimit) ?? []
    }

    private func cleanupCustomFileIfUnused(_ oldURL: String?, replacingWith newURL: String?) {
        guard let oldURL, oldURL != newURL, oldURL.hasPrefix(Self.customPrefix) else { return }
        if service?.referencesOverrideURL(oldURL) == true { return }
        guard let file = customArtFileURL(for: oldURL) else { return }
        try? FileManager.default.removeItem(at: file)
    }

    private func customArtFileURL(for pseudoURL: String) -> URL? {
        guard pseudoURL.hasPrefix(Self.customPrefix) else { return nil }
        let name = String(pseudoURL.dropFirst(Self.customPrefix.count))
        guard let dir = lock.withLock({ customArt }),
              !name.isEmpty, !name.contains("/"), !name.contains("\\"), !name.contains(".."),
              name.range(of: #"^[A-Za-z0-9._-]+$"#, options: .regularExpression) != nil else { return nil }
        return dir.appendingPathComponent(name)
    }

    public func url(for thumbnail: String?) async -> URL? {
        guard let t = thumbnail, !t.isEmpty else { return nil }
        if t.hasPrefix("https://") || t.hasPrefix("http://") { return URL(string: t) }
        if t.hasPrefix("ytp-plex://") {
            let path = String(t.dropFirst("ytp-plex://".count))
            guard path.hasPrefix("/library/metadata/"), !path.contains(".."),
                  let base = settings.string(SettingsKey.plexURL), let token = secrets.secret(SecretKey.plexToken) else { return nil }
            return URLEncoding.url(base + "/photo/:/transcode", query: [("width", "400"), ("height", "400"), ("minSize", "1"), ("upscale", "1"),
                                                                       ("url", path), ("X-Plex-Token", token)])
        }
        if t.hasPrefix("ytp-jf://") {
            let id = String(t.dropFirst("ytp-jf://".count))
            guard let base = settings.string(SettingsKey.jellyfinURL), let token = secrets.secret(SecretKey.jellyfinToken) else { return nil }
            return URLEncoding.url("\(base)/Items/\(id)/Images/Primary", query: [("maxWidth", "400"), ("maxHeight", "400"), ("quality", "90"), ("api_key", token)])
        }
        if t.hasPrefix("ytp-folder://") {
            let id = String(t.dropFirst("ytp-folder://".count))
            guard let dir = lock.withLock({ folderArt }), MediaID.isValidAnyId(id) else { return nil }
            let file = dir.appendingPathComponent(id + ".jpg")
            return FileManager.default.fileExists(atPath: file.path) ? file : nil
        }
        if t.hasPrefix(Self.customPrefix) {
            guard let file = customArtFileURL(for: t) else { return nil }
            return FileManager.default.fileExists(atPath: file.path) ? file : nil
        }
        return nil
    }
}
