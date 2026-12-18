#if os(iOS)
import Foundation
import Observation
import YTPCore
import YTPData
import YTPPlayback

/// Manages explicit user offline downloads: up to 2 concurrent downloads into `AudioCacheStore`,
/// pinned in `PinnedDownloadStore` so cache retention/purge never evicts them.
@MainActor
@Observable
final class OfflineDownloadManager {
    private(set) var states: [String: DownloadState] = [:]
    private(set) var downloadedIDs: Set<String> = []
    private(set) var activeCount: Int = 0
    private(set) var totalDownloadedBytes: Int64 = 0

    @ObservationIgnored private let cache: AudioCacheStore
    @ObservationIgnored private let pinned: PinnedDownloadStore
    @ObservationIgnored private let resolver: PlaybackSourceResolver
    @ObservationIgnored private let settings: any SettingsService
    @ObservationIgnored private let tracks: (any TrackStore)?
    @ObservationIgnored private let notifier: any UserNotifying
    @ObservationIgnored private let changes: ChangeBroadcaster
    @ObservationIgnored private let cellularCheck: (@MainActor () -> Bool)?
    @ObservationIgnored private let network = NetworkMonitor()
    @ObservationIgnored private var currentInterface: NetworkInterface = .unknown

    @ObservationIgnored private let maxConcurrent = 2
    @ObservationIgnored private var pendingQueue: [(track: Track, collectionId: String?)] = []
    @ObservationIgnored private var activeTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var changeListener: Task<Void, Never>?
    @ObservationIgnored private var started = false

    @ObservationIgnored private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.timeoutIntervalForRequest = 30
        config.httpMaximumConnectionsPerHost = 2
        return URLSession(configuration: config)
    }()

    init(
        cache: AudioCacheStore,
        pinned: PinnedDownloadStore,
        resolver: PlaybackSourceResolver,
        settings: any SettingsService,
        tracks: (any TrackStore)? = nil,
        notifier: any UserNotifying,
        changes: ChangeBroadcaster,
        isOnCellular: (@MainActor () -> Bool)? = nil
    ) {
        self.cache = cache
        self.pinned = pinned
        self.resolver = resolver
        self.settings = settings
        self.tracks = tracks
        self.notifier = notifier
        self.changes = changes
        self.cellularCheck = isOnCellular
    }

    /// Wires purge protection on `AudioCacheStore`, starts network monitoring, and loads initial download state.
    func start() {
        guard !started else { return }
        started = true
        let pinnedStore = self.pinned
        let audioCache = self.cache
        Task {
            await audioCache.setPinnedProvider { pinnedStore.allPinnedIDs() }
        }
        if cellularCheck == nil {
            network.start { [weak self] status in
                self?.currentInterface = status.interface
            }
        }
        let stream = changes.changes()
        changeListener = Task { [weak self] in
            for await change in stream {
                switch change {
                case .audioCache, .downloads:
                    await self?.refresh()
                default:
                    break
                }
            }
        }
        Task { [weak self] in
            await self?.refresh()
        }
    }

    /// Reloads `downloadedIDs` (`pinned ∩ cached`) and `totalDownloadedBytes` from disk.
    func refresh() async {
        let pinnedIDs = pinned.allPinnedIDs()
        let cachedIDs = await cache.cachedVideoIDs()
        let present = pinnedIDs.intersection(cachedIDs).union(pinnedIDs.filter { MediaID.isLocalId($0) })
        downloadedIDs = present

        for id in present {
            if states[id]?.isActive != true {
                states[id] = .downloaded
            }
        }
        for (id, st) in states where st.isDownloaded && !present.contains(id) {
            states[id] = .notDownloaded
        }
        totalDownloadedBytes = await cache.sizeBytes(for: present)
    }

    func state(for videoId: String) -> DownloadState {
        if let s = states[videoId] {
            if s.isActive { return s }
            if case .failed = s { return s }
        }
        if downloadedIDs.contains(videoId) { return .downloaded }
        return states[videoId] ?? .notDownloaded
    }

    func progress(for tracks: [Track]) -> CollectionDownloadProgress {
        var completed = 0
        var active = 0
        var failed = 0
        for track in tracks {
            switch state(for: track.videoId) {
            case .downloaded:
                completed += 1
            case .queued, .downloading:
                active += 1
            case .failed:
                failed += 1
            case .notDownloaded:
                break
            }
        }
        return CollectionDownloadProgress(total: tracks.count, completed: completed, active: active, failed: failed)
    }

    func download(track: Track, collectionId: String? = nil) {
        download(tracks: [track], collectionId: collectionId)
    }

    func download(tracks items: [Track], collectionId: String? = nil) {
        guard !items.isEmpty else { return }
        if !started { start() }

        let device = settings.devicePrefs()
        if device.downloadOverWifiOnly && isCurrentlyOnCellular() {
            notifier.toast("Downloads are set to Wi-Fi only (Settings → Offline & downloads)")
            return
        }

        var enqueued = 0
        for track in items {
            let id = track.videoId
            guard !id.isEmpty else { continue }
            if downloadedIDs.contains(id) {
                pinned.pin(videoId: id, collectionId: collectionId)
                states[id] = .downloaded
                continue
            }
            if state(for: id).isActive { continue }
            if device.offlineMode {
                continue
            }
            states[id] = .queued
            pendingQueue.append((track: track, collectionId: collectionId))
            enqueued += 1
        }

        if enqueued == 0 && device.offlineMode && items.contains(where: { !downloadedIDs.contains($0.videoId) }) {
            notifier.toast("Turn off Offline Mode to download new songs")
            return
        }

        updateActiveCount()
        pumpQueue()
    }

    func cancel(videoId: String) {
        pendingQueue.removeAll { $0.track.videoId == videoId }
        if let task = activeTasks.removeValue(forKey: videoId) {
            task.cancel()
        }
        states[videoId] = downloadedIDs.contains(videoId) ? .downloaded : .notDownloaded
        updateActiveCount()
        pumpQueue()
    }

    func cancel(tracks items: [Track]) {
        let ids = Set(items.map(\.videoId))
        pendingQueue.removeAll { ids.contains($0.track.videoId) }
        for id in ids {
            if let task = activeTasks.removeValue(forKey: id) {
                task.cancel()
            }
            states[id] = downloadedIDs.contains(id) ? .downloaded : .notDownloaded
        }
        updateActiveCount()
        pumpQueue()
    }

    func removeDownload(videoId: String) {
        cancel(videoId: videoId)
        pinned.unpin(videoId: videoId)
        downloadedIDs.remove(videoId)
        states[videoId] = .notDownloaded
        Task { [weak self] in
            guard let self else { return }
            await self.cache.remove(videoId: videoId)
            await self.refresh()
        }
    }

    func removeDownloads(tracks items: [Track]) {
        guard !items.isEmpty else { return }
        cancel(tracks: items)
        let ids = items.map(\.videoId)
        for id in ids {
            pinned.unpin(videoId: id)
            downloadedIDs.remove(id)
            states[id] = .notDownloaded
        }
        Task { [weak self] in
            guard let self else { return }
            for id in ids {
                await self.cache.remove(videoId: id)
            }
            await self.refresh()
        }
    }

    func removeAllDownloads() {
        pendingQueue.removeAll()
        for (_, task) in activeTasks { task.cancel() }
        activeTasks.removeAll()
        let ids = pinned.allPinnedIDs()
        pinned.unpinAll()
        downloadedIDs.removeAll()
        states.removeAll()
        totalDownloadedBytes = 0
        updateActiveCount()
        Task { [weak self] in
            guard let self else { return }
            for id in ids {
                await self.cache.remove(videoId: id)
            }
            await self.refresh()
        }
    }

    // MARK: - Queue Execution

    private func isCurrentlyOnCellular() -> Bool {
        if let cellularCheck { return cellularCheck() }
        return currentInterface == .cellular
    }

    private func updateActiveCount() {
        activeCount = activeTasks.count + pendingQueue.count
    }

    private func pumpQueue() {
        while activeTasks.count < maxConcurrent, !pendingQueue.isEmpty {
            let item = pendingQueue.removeFirst()
            let id = item.track.videoId
            states[id] = .downloading(progress: 0)
            let task = Task { [weak self] in
                guard let self else { return }
                await self.runDownload(track: item.track, collectionId: item.collectionId)
                self.activeTasks.removeValue(forKey: id)
                self.updateActiveCount()
                self.pumpQueue()
            }
            activeTasks[id] = task
        }
        updateActiveCount()
    }

    private func runDownload(track: Track, collectionId: String?) async {
        let id = track.videoId
        tracks?.upsert([track])
        do {
            let source = try await RequestContext.$priority.withValue(.background) {
                try await RequestContext.$origin.withValue("download") {
                    try await self.resolver.resolve(track, budgetKbps: nil)
                }
            }
            try Task.checkCancellation()

            switch source {
            case .cachedFile(let url, _):
                if let cachedId = CacheNaming.cachedId(fileName: url.lastPathComponent), cachedId != id {
                    pinned.pin(videoId: cachedId, collectionId: collectionId)
                }
                finishTrack(id: id, collectionId: collectionId)

            case .localFile:
                finishTrack(id: id, collectionId: collectionId)

            case .youtube(var resolved):
                guard !resolved.isLive else {
                    throw YTPError.unavailable("Livestreams can't be downloaded")
                }
                let tempURL = makeTempURL(videoId: id)
                defer { try? FileManager.default.removeItem(at: tempURL) }

                do {
                    try await Self.downloadYouTube(
                        resolved: resolved,
                        to: tempURL,
                        session: session,
                        onProgress: { [weak self] p in
                            Task { @MainActor [weak self] in
                                guard let self, self.activeTasks[id] != nil else { return }
                                self.states[id] = .downloading(progress: p)
                            }
                        }
                    )
                } catch let error as DownloadHTTPRejectedError {
                    // Single re-resolve retry if googlevideo rejected the first client's URL (403/410).
                    try Task.checkCancellation()
                    Log.warn("offline download \(id): HTTP \(error.statusCode), re-resolving")
                    try? FileManager.default.removeItem(at: tempURL)
                    resolved = try await resolver.reresolveYouTube(
                        videoId: resolved.videoId,
                        level: .high,
                        startAfter: resolved.client
                    )
                    try await Self.downloadYouTube(
                        resolved: resolved,
                        to: tempURL,
                        session: session,
                        onProgress: { [weak self] p in
                            Task { @MainActor [weak self] in
                                guard let self, self.activeTasks[id] != nil else { return }
                                self.states[id] = .downloading(progress: p)
                            }
                        }
                    )
                }

                try Task.checkCancellation()
                try await cache.storeDownloaded(
                    videoId: resolved.videoId,
                    from: tempURL,
                    artist: track.artist,
                    title: track.title,
                    fileExtension: CacheNaming.fileExtension
                )
                if resolved.videoId != id {
                    pinned.pin(videoId: resolved.videoId, collectionId: collectionId)
                }
                finishTrack(id: id, collectionId: collectionId)

            case .library(let stream, let item):
                let tempURL = makeTempURL(videoId: id)
                defer { try? FileManager.default.removeItem(at: tempURL) }

                try await Self.downloadStream(
                    url: stream.url,
                    headers: stream.headers,
                    to: tempURL,
                    session: session,
                    onProgress: { [weak self] p in
                        Task { @MainActor [weak self] in
                            guard let self, self.activeTasks[id] != nil else { return }
                            self.states[id] = .downloading(progress: p)
                        }
                    }
                )
                try Task.checkCancellation()
                let isMp3 = item.codec?.lowercased() == "mp3" || stream.url.pathExtension.lowercased() == "mp3"
                try await cache.storeDownloaded(
                    videoId: id,
                    from: tempURL,
                    artist: track.artist,
                    title: track.title,
                    fileExtension: isMp3 ? CacheNaming.serverExtension : CacheNaming.fileExtension
                )
                finishTrack(id: id, collectionId: collectionId)
            }
        } catch {
            if Task.isCancelled || YTPError.wrap(error) == .cancelled {
                states[id] = downloadedIDs.contains(id) ? .downloaded : .notDownloaded
            } else {
                let message = YTPError.wrap(error).message
                states[id] = .failed(message)
                Log.warn("offline download failed for \(id): \(message)")
            }
        }
    }

    private func finishTrack(id: String, collectionId: String?) {
        pinned.pin(videoId: id, collectionId: collectionId)
        downloadedIDs.insert(id)
        states[id] = .downloaded
        Task { [weak self] in
            guard let self else { return }
            self.totalDownloadedBytes = await self.cache.sizeBytes(for: self.downloadedIDs)
        }
    }

    private func makeTempURL(videoId: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("ytp-dl-\(videoId)-\(UUID().uuidString).part")
    }

    // MARK: - Transfer Helpers

    private struct DownloadHTTPRejectedError: Error {
        let statusCode: Int
    }

    /// Downloads a YouTube audio stream using bounded 2 MiB `Range` requests (avoids googlevideo throttling)
    /// when `contentLength` is known, falling back to progressive streaming otherwise.
    private nonisolated static func downloadYouTube(
        resolved: ResolvedAudio,
        to destination: URL,
        session: URLSession,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let safeHeaders = resolved.headers.filter { $0.key.lowercased() != "cookie" }
        guard let total = resolved.contentLength, total > 0 else {
            try await downloadStream(url: resolved.url, headers: safeHeaders, to: destination, session: session, onProgress: onProgress)
            return
        }

        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) { try? fm.removeItem(at: destination) }
        guard fm.createFile(atPath: destination.path, contents: nil) else {
            throw YTPError.unavailable("Couldn't create temporary download file")
        }
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }

        let chunkSize: Int64 = 2 * 1024 * 1024
        var offset: Int64 = 0
        while offset < total {
            try Task.checkCancellation()
            let end = min(offset + chunkSize - 1, total - 1)
            var req = URLRequest(url: resolved.url)
            req.cachePolicy = .reloadIgnoringLocalCacheData
            for (k, v) in safeHeaders { req.setValue(v, forHTTPHeaderField: k) }
            req.setValue("bytes=\(offset)-\(end)", forHTTPHeaderField: "Range")
            req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")

            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse else {
                throw YTPError.network("Invalid response while downloading")
            }
            if http.statusCode == 403 || http.statusCode == 410 {
                throw DownloadHTTPRejectedError(statusCode: http.statusCode)
            }
            guard http.statusCode == 206 || (http.statusCode == 200 && offset == 0) else {
                throw YTPError.network("Download failed (HTTP \(http.statusCode))")
            }
            guard !data.isEmpty else {
                throw YTPError.network("Empty chunk received while downloading")
            }

            try handle.write(contentsOf: data)
            offset += Int64(data.count)
            onProgress(min(1.0, Double(offset) / Double(total)))

            if http.statusCode == 200 {
                break
            }
        }
        try handle.synchronize()
    }

    /// Streams an HTTP response progressively to `destination` in 64 KiB write buffers.
    private nonisolated static func downloadStream(
        url: URL,
        headers: [String: String],
        to destination: URL,
        session: URLSession,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")

        let (bytes, response) = try await session.bytes(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw YTPError.network("Invalid response while downloading")
        }
        if http.statusCode == 403 || http.statusCode == 410 {
            throw DownloadHTTPRejectedError(statusCode: http.statusCode)
        }
        guard (200...299).contains(http.statusCode) else {
            throw YTPError.network("Download failed (HTTP \(http.statusCode))")
        }

        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) { try? fm.removeItem(at: destination) }
        guard fm.createFile(atPath: destination.path, contents: nil) else {
            throw YTPError.unavailable("Couldn't create temporary download file")
        }
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }

        let expected = response.expectedContentLength
        let bufferLimit = 64 * 1024
        var buffer = Data()
        buffer.reserveCapacity(bufferLimit)
        var received: Int64 = 0
        var lastReported = 0.0

        for try await byte in bytes {
            try Task.checkCancellation()
            buffer.append(byte)
            if buffer.count >= bufferLimit {
                try handle.write(contentsOf: buffer)
                received += Int64(buffer.count)
                buffer.removeAll(keepingCapacity: true)
                if expected > 0 {
                    let frac = min(1.0, Double(received) / Double(expected))
                    if frac - lastReported >= 0.02 || frac >= 1.0 {
                        lastReported = frac
                        onProgress(frac)
                    }
                }
            }
        }
        if !buffer.isEmpty {
            try handle.write(contentsOf: buffer)
            received += Int64(buffer.count)
        }
        guard received > 0 else {
            throw YTPError.network("Downloaded file was empty")
        }
        try handle.synchronize()
        onProgress(1.0)
    }
}
#endif
