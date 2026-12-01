#if os(iOS)
import Foundation
import YTPCore

/// `FolderAccess`: security-scoped bookmark of the picked folder, scanner (FileManager enumeration +
/// AVFoundation tags, embedded art to `artDirectory`), writes `FolderIndexStore` (spec-playback 4.2).
/// The access scope stays open while the app runs, so playing (also over Bluetooth/CarPlay) works.
final class FolderAccessManager: FolderAccess, @unchecked Sendable {
    let index: any FolderIndexStore
    let settings: any KeyValueStore
    let artDirectory: URL
    let changes: ChangeBroadcaster

    private let lock = NSLock()
    private var root: URL?
    private var restored = false
    private var current = FolderState()
    private var scanTask: Task<Void, Never>?

    init(index: any FolderIndexStore, settings: any KeyValueStore, artDirectory: URL, changes: ChangeBroadcaster) {
        self.index = index
        self.settings = settings
        self.artDirectory = artDirectory
        self.changes = changes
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
        let accessing = url.startAccessingSecurityScopedResource()
        let data: Data
        do {
            data = try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
        } catch {
            if accessing { url.stopAccessingSecurityScopedResource() }
            throw YTPError.badRequest("That folder can't be kept: \(error.localizedDescription)")
        }
        let old: URL? = lock.withLock {
            let o = root
            root = url
            restored = true
            current = FolderState(state: .ready, name: url.lastPathComponent, tracks: 0)
            return o
        }
        if let old, old != url { old.stopAccessingSecurityScopedResource() }
        let previousBookmark = settings.string(SettingsKey.folderBookmark)
        settings.set(SettingsKey.folderBookmark, data.base64EncodedString())
        settings.set(SettingsKey.folderName, url.lastPathComponent)
        if previousBookmark != nil, old?.standardizedFileURL != url.standardizedFileURL {
            // Switching folder clears the index (and the art made from it).
            index.removeAll()
            try? FileManager.default.removeItem(at: artDirectory)
        }
        publish()
        startScan()
    }

    func rescan() async {
        restoreIfNeeded()
        guard lock.withLock({ current.state == .ready }) else { return }
        startScan()
    }

    func remove() async {
        scanTask?.cancel()
        let old: URL? = lock.withLock {
            let o = root
            root = nil
            current = FolderState()
            return o
        }
        old?.stopAccessingSecurityScopedResource()
        settings.set(SettingsKey.folderBookmark, nil)
        settings.set(SettingsKey.folderName, nil)
        settings.set(SettingsKey.folderLastScan, nil)
        index.removeAll()
        try? FileManager.default.removeItem(at: artDirectory)
        publish()
    }

    /// At launch: resolve the bookmark and rescan (incremental) when access is granted.
    func restoreAtLaunch() {
        restoreIfNeeded()
        if lock.withLock({ current.state == .ready }) { startScan() }
    }

    // MARK: internals

    private func restoreIfNeeded() {
        let go: Bool = lock.withLock {
            if restored { return false }
            restored = true
            return true
        }
        guard go else { return }
        guard let b64 = settings.string(SettingsKey.folderBookmark), let data = Data(base64Encoded: b64) else {
            lock.withLock { current = FolderState() }
            return
        }
        let name = settings.string(SettingsKey.folderName)
        let lastScan = settings.int(SettingsKey.folderLastScan)
        let tracks = index.rows().count
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else {
            lock.withLock { current = FolderState(state: .repick, name: name, tracks: tracks, lastScanAt: lastScan) }
            return
        }
        guard url.startAccessingSecurityScopedResource() || FileManager.default.isReadableFile(atPath: url.path) else {
            lock.withLock { current = FolderState(state: .permission, name: name, tracks: tracks, lastScanAt: lastScan) }
            return
        }
        if stale, let fresh = try? url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil) {
            settings.set(SettingsKey.folderBookmark, fresh.base64EncodedString())
        }
        lock.withLock {
            root = url
            current = FolderState(state: .ready, name: name ?? url.lastPathComponent, tracks: tracks, lastScanAt: lastScan)
        }
    }

    private func startScan() {
        guard let root = lock.withLock({ root }) else { return }
        scanTask?.cancel()
        lock.withLock {
            current.scanning = true
            current.scanned = 0
            current.error = nil
        }
        publish()
        let scanner = FolderScanner(root: root, index: index, artDirectory: artDirectory, progress: { [weak self] n in
            guard let self else { return }
            self.lock.withLock { self.current.scanned = n }
            self.publish()
        })
        scanTask = Task.detached(priority: .utility) { [weak self] in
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
    }

    private func publish() {
        changes.publish(.folder(lock.withLock { current }))
    }
}
#endif
