#if os(iOS)
import Foundation
import YTPCore
import YTPPlayback

/// `FolderAccess`: security-scoped bookmark of the picked folder, scanner (FileManager enumeration +
/// AVFoundation tags, embedded art to `artDirectory`), writes `FolderIndexStore` (spec-playback 4.2).
/// The access scope stays open while the app runs, so playing (also over Bluetooth/CarPlay) works.
final class FolderAccessManager: FolderAccess, @unchecked Sendable {
    let index: any FolderIndexStore
    let settings: any KeyValueStore
    let artDirectory: URL
    let changes: ChangeBroadcaster
    /// The app's Documents folder (visible in Files): scan root of the app's-folder mode, home of `Music/`.
    let documents: URL

    private let lock = NSLock()
    /// Serialises bookmark restoration so concurrent `rootURL()` calls at cold launch wait for `root` instead of
    /// seeing `restored == true` while `root` is still nil.
    private let restoreLock = NSLock()
    private var root: URL?
    private var restored = false
    private var current = FolderState()
    private var scanTask: Task<Void, Never>?
    private var deferredScanTask: Task<Void, Never>?
    private var cacheChangeListenerTask: Task<Void, Never>?
    private var cacheRescanDebounceTask: Task<Void, Never>?
    private var mode: FolderMode = .appFolder(includeCache: true)
    private static let modeKey = "folder.mode"
    /// Stored in `folder.bookmark` in the app's-folder mode (it needs none, but `FolderLibrary.isReady` looks for one).
    private static let appMarker = "app-folder"
    private static let defaultAppFolderName = "YTP Music (Local & Cache)"

    init(index: any FolderIndexStore, settings: any KeyValueStore, artDirectory: URL, changes: ChangeBroadcaster, documents: URL) {
        self.documents = documents
        self.index = index
        self.settings = settings
        self.artDirectory = artDirectory
        self.changes = changes
    }

    deinit {
        scanTask?.cancel()
        deferredScanTask?.cancel()
        cacheChangeListenerTask?.cancel()
        cacheRescanDebounceTask?.cancel()
    }

    func state() async -> FolderState {
        restoreIfNeeded()
        return lock.withLock { current }
    }

    func rootURL() async -> URL? {
        restoreIfNeeded()
        return lock.withLock { current.state == .ready ? root : nil }
    }

    func pick(folder url: URL) async throws {
        // The picker hands over a security-scoped URL; the scope has to be open to read the folder and to bookmark it.
        let accessing = url.startAccessingSecurityScopedResource()
        func fail(_ message: String) -> YTPError {
            if accessing { url.stopAccessingSecurityScopedResource() }
            return YTPError.badRequest(message)
        }
        guard (try? FileManager.default.contentsOfDirectory(atPath: url.path)) != nil else {
            throw fail("iOS didn't allow reading \"\(url.lastPathComponent)\". Pick it again, or use the app's folder.")
        }
        let data: Data
        do {
            // Default options: on iOS a plain bookmark of a security-scoped URL keeps the scope (`.minimalBookmark`
            // drops what a folder needs to be listed again after a relaunch; `.withSecurityScope` is macOS only).
            data = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        } catch {
            throw fail("That folder can't be kept: \(error.localizedDescription)")
        }
        switchTo(root: url, mode: .picked, name: url.lastPathComponent, bookmark: data.base64EncodedString())
    }

    /// Activates the unified app folder (`Documents/Cache` + `Documents/Music`), clearing any custom external folder bookmark.
    func useDefaultAppFolder() async throws {
        let cache = documents.appendingPathComponent(FolderMode.cacheFolderName, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        } catch {
            throw YTPError.badRequest("The app's folder can't be created: \(error.localizedDescription)")
        }
        switchTo(root: documents, mode: .appFolder(includeCache: true), name: Self.defaultAppFolderName, bookmark: Self.appMarker)
    }

    /// Unified app folder (`Documents/Cache` + `Documents/Music`), always including cache.
    func useAppFolder(includeCache: Bool = true) async throws {
        try await useDefaultAppFolder()
    }

    private func switchTo(root url: URL, mode newMode: FolderMode, name: String, bookmark: String) {
        let old: URL? = lock.withLock {
            let o = root
            root = url
            restored = true
            mode = newMode
            current = FolderState(state: .ready, name: name, tracks: 0)
            return o
        }
        let previousBookmark = settings.string(SettingsKey.folderBookmark)
        let sameRoot = old?.standardizedFileURL == url.standardizedFileURL
        if let old, !sameRoot, old.standardizedFileURL != documents.standardizedFileURL {
            old.stopAccessingSecurityScopedResource()
        }
        settings.set(SettingsKey.folderBookmark, bookmark)
        settings.set(SettingsKey.folderName, name)
        settings.set(Self.modeKey, newMode.stored)
        if previousBookmark != nil, !sameRoot {
            // Switching folder clears the index (and the art made from it).
            index.removeAll()
            try? FileManager.default.removeItem(at: artDirectory)
        }
        publish()
        startScan()
    }

    /// Whether the app's folder (not a picked one) is the library, and whether it includes the cache.
    func appFolderMode() -> (active: Bool, includeCache: Bool) {
        restoreIfNeeded()
        let m = lock.withLock { mode }
        if case .appFolder = m { return (true, true) }
        return (false, false)
    }

    /// Whether a custom external picked folder is active (as opposed to the unified app folder).
    func isUsingCustomFolder() -> Bool {
        restoreIfNeeded()
        return lock.withLock { restored && mode == .picked && current.state != .none }
    }

    func rescan() async {
        restoreIfNeeded()
        guard lock.withLock({ current.state == .ready }) else { return }
        startScan()
    }

    func remove() async {
        lock.withLock {
            deferredScanTask?.cancel()
            scanTask?.cancel()
            cacheRescanDebounceTask?.cancel()
        }
        let old: URL? = lock.withLock {
            let o = root
            root = nil
            current = FolderState()
            mode = .appFolder(includeCache: true)
            return o
        }
        if let old, old.standardizedFileURL != documents.standardizedFileURL {
            old.stopAccessingSecurityScopedResource()
        }
        settings.set(SettingsKey.folderLastScan, nil)
        index.removeAll()
        try? FileManager.default.removeItem(at: artDirectory)
        let cache = documents.appendingPathComponent(FolderMode.cacheFolderName, isDirectory: true)
        try? FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        switchTo(root: documents, mode: .appFolder(includeCache: true), name: Self.defaultAppFolderName, bookmark: Self.appMarker)
    }

    /// At launch: resolve the bookmark (or activate the unified app folder) immediately so playback can open folder
    /// files right away, subscribe to `.audioCache` changes for debounced rescans, and defer the initial incremental
    /// rescan by a few seconds so cold-start playback never contends with NSFileCoordinator or SQLite.
    func restoreAtLaunch() {
        restoreIfNeeded()
        startObservingCacheChanges()
        guard lock.withLock({ current.state == .ready }) else { return }
        let task = Task.detached(priority: .background) { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard let self, !Task.isCancelled else { return }
            if self.lock.withLock({ self.current.state == .ready }) { self.startScan() }
        }
        lock.withLock {
            deferredScanTask?.cancel()
            deferredScanTask = task
        }
    }

    // MARK: internals

    private func startObservingCacheChanges() {
        let alreadyListening = lock.withLock { cacheChangeListenerTask != nil }
        guard !alreadyListening else { return }
        let stream = changes.changes()
        let task = Task.detached(priority: .utility) { [weak self] in
            for await change in stream {
                if Task.isCancelled { break }
                if case .audioCache = change {
                    self?.scheduleCacheChangeRescan()
                }
            }
        }
        lock.withLock {
            if cacheChangeListenerTask == nil {
                cacheChangeListenerTask = task
            } else {
                task.cancel()
            }
        }
    }

    private func scheduleCacheChangeRescan() {
        let shouldRescan = lock.withLock { () -> Bool in
            guard current.state == .ready else { return false }
            if case .appFolder = mode { return true }
            return false
        }
        guard shouldRescan else { return }
        let task = Task.detached(priority: .utility) { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, !Task.isCancelled else { return }
            await self.rescan()
        }
        lock.withLock {
            cacheRescanDebounceTask?.cancel()
            cacheRescanDebounceTask = task
        }
    }

    private func activateUnifiedAppFolder(tracks: Int, lastScan: Int?) {
        let cache = documents.appendingPathComponent(FolderMode.cacheFolderName, isDirectory: true)
        try? FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let unifiedMode = FolderMode.appFolder(includeCache: true)
        settings.set(SettingsKey.folderBookmark, Self.appMarker)
        settings.set(SettingsKey.folderName, Self.defaultAppFolderName)
        settings.set(Self.modeKey, unifiedMode.stored)
        lock.withLock {
            mode = unifiedMode
            root = documents
            current = FolderState(state: .ready, name: Self.defaultAppFolderName, tracks: tracks, lastScanAt: lastScan)
        }
    }

    private func restoreIfNeeded() {
        if lock.withLock({ restored }) { return }
        restoreLock.lock()
        defer { restoreLock.unlock() }
        if lock.withLock({ restored }) { return }
        defer { lock.withLock { restored = true } }
        let lastScan = settings.int(SettingsKey.folderLastScan)
        let tracks = index.rows().count
        guard let b64 = settings.string(SettingsKey.folderBookmark) else {
            activateUnifiedAppFolder(tracks: tracks, lastScan: lastScan)
            return
        }
        let stored = FolderMode(stored: settings.string(Self.modeKey))
        let isAppFolder: Bool
        if case .appFolder = stored { isAppFolder = true } else { isAppFolder = false }
        if b64 == Self.appMarker || isAppFolder {
            activateUnifiedAppFolder(tracks: tracks, lastScan: lastScan)
            return
        }
        guard let data = Data(base64Encoded: b64) else {
            activateUnifiedAppFolder(tracks: tracks, lastScan: lastScan)
            return
        }
        let name = settings.string(SettingsKey.folderName)
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else {
            lock.withLock {
                mode = .picked
                current = FolderState(state: .repick, name: name, tracks: tracks, lastScanAt: lastScan)
            }
            return
        }
        guard url.startAccessingSecurityScopedResource() || FileManager.default.isReadableFile(atPath: url.path) else {
            lock.withLock {
                mode = .picked
                current = FolderState(state: .permission, name: name, tracks: tracks, lastScanAt: lastScan)
            }
            return
        }
        if stale, let fresh = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
            settings.set(SettingsKey.folderBookmark, fresh.base64EncodedString())
        }
        lock.withLock {
            mode = .picked
            root = url
            current = FolderState(state: .ready, name: name ?? url.lastPathComponent, tracks: tracks, lastScanAt: lastScan)
        }
    }

    private func startScan() {
        let rootAndTop: (URL, Set<String>?)? = lock.withLock {
            deferredScanTask?.cancel()
            cacheRescanDebounceTask?.cancel()
            guard let root else { return nil }
            scanTask?.cancel()
            current.scanning = true
            current.scanned = 0
            current.error = nil
            return (root, mode.includedTopLevel)
        }
        guard let (root, top) = rootAndTop else { return }
        publish()
        let scanner = FolderScanner(root: root, index: index, artDirectory: artDirectory, includedTopLevel: top, progress: { [weak self] n in
            guard let self else { return }
            self.lock.withLock { self.current.scanned = n }
            self.publish()
        })
        let task = Task.detached(priority: .utility) { [weak self] in
            let result = await scanner.scan()
            guard let self, !Task.isCancelled else { return }
            let now = Int(Date().timeIntervalSince1970)
            self.settings.set(SettingsKey.folderLastScan, int: now)
            self.lock.withLock {
                self.current.scanning = false
                self.current.tracks = result.tracks
                self.current.lastScanAt = now
                self.current.error = result.error
            }
            self.publish()
        }
        lock.withLock { scanTask = task }
    }

    private func publish() {
        changes.publish(.folder(lock.withLock { current }))
    }
}
#endif
