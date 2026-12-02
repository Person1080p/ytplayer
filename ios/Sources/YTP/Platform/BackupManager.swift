#if os(iOS)
import Foundation
import Observation
import UIKit
import YTPCore
import YTPData

enum BackupFolderError: Error {
    case notChosen
    case unavailable
    case insideApp

    var message: String {
        switch self {
        case .notChosen: return "Choose a backup folder first."
        case .unavailable: return "The backup folder isn't available any more. Choose the folder again."
        case .insideApp: return "Pick a folder outside YTP Music (iCloud Drive, for example), or the backups would be deleted along with the app."
        }
    }
}

/// Settings → "Backup & restore": the chosen folder (a security-scoped bookmark), "Back up now", the daily automatic
/// backup (when the app goes to the background, plus a BGProcessingTask) and the last result. The core is `BackupService`.
/// Its own settings live in UserDefaults under `backup.*`, not in SQLite, so restoring a backup never overwrites them.
@MainActor
@Observable
final class BackupManager {
    static let shared = BackupManager()

    struct Last: Codable, Equatable {
        var date: Date
        var size: Int64
        var name: String
        var location: String
    }

    private enum Key {
        static let bookmark = "backup.bookmark"
        static let folderName = "backup.folderName"
        static let auto = "backup.auto"
        static let secrets = "backup.includeSecrets"
        static let last = "backup.last"
        static let error = "backup.error"
        static let cardDismissed = "backup.restoreCardDismissed"
    }

    private(set) var last: Last?
    private(set) var folderName: String?
    private(set) var busy = false
    private(set) var errorMessage: String?
    private(set) var hasPassword = false
    var autoEnabled: Bool { didSet { defaults.set(autoEnabled, forKey: Key.auto); if autoEnabled { BackgroundJobs.scheduleBackup() } } }
    var includeSecrets: Bool { didSet { defaults.set(includeSecrets, forKey: Key.secrets) } }

    @ObservationIgnored private let defaults = UserDefaults.standard

    private init() {
        autoEnabled = defaults.bool(forKey: Key.auto)
        includeSecrets = defaults.bool(forKey: Key.secrets)
        folderName = defaults.string(forKey: Key.folderName)
        errorMessage = defaults.string(forKey: Key.error)
        last = defaults.data(forKey: Key.last).flatMap { try? JSONDecoder().decode(Last.self, from: $0) }
        hasPassword = !(KeychainSecretStore().secret(BackupFormat.passwordSecretKey) ?? "").isEmpty
    }

    var hasFolder: Bool { defaults.data(forKey: Key.bookmark) != nil }

    // MARK: Service

    /// Built on demand from the composition root (no stored copy, so nothing here needs `AppEnvironment` to change).
    func makeService() -> BackupService {
        let env = AppEnvironment.shared
        let cacheDir = env.paths.audioCache
        let info = Bundle.main.infoDictionary ?? [:]
        let version = BuildVersion(version: info["CFBundleShortVersionString"] as? String ?? "1.0.0", build: info["CFBundleVersion"] as? String ?? "1")
        return BackupService(store: env.store, secrets: env.secrets, prefs: UserDefaultsBackupPrefs(), crypto: AppleBackupCrypto(),
                             changes: env.changes, version: version, cachedVideoIds: { Self.cachedIds(in: cacheDir) }, sync: env.sync)
    }

    nonisolated static func cachedIds(in dir: URL) -> [String] {
        guard let e = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) else { return [] }
        var ids = Set<String>()
        for case let url as URL in e where url.pathExtension.lowercased() == "m4a" || url.pathExtension.lowercased() == "mp3" {
            let n = url.deletingPathExtension().lastPathComponent
            if n.hasSuffix("]"), let open = n.lastIndex(of: "[") {
                let id = String(n[n.index(after: open)..<n.index(before: n.endIndex)])
                if id.count == 11 { ids.insert(id) }
            }
        }
        return ids.sorted()
    }

    // MARK: Password (Keychain, so automatic backups can use it)

    func setPassword(_ password: String) {
        KeychainSecretStore().setSecret(BackupFormat.passwordSecretKey, password.isEmpty ? nil : password)
        hasPassword = !password.isEmpty
    }

    private func options() throws -> BackupOptions {
        guard includeSecrets else { return BackupOptions() }
        guard let pw = KeychainSecretStore().secret(BackupFormat.passwordSecretKey), !pw.isEmpty else {
            throw BackupError.passwordRequired
        }
        return BackupOptions(includeSecrets: true, password: pw)
    }

    // MARK: Folder

    func chooseFolder() {
        FolderPickerPresenter.shared.present { [self] result in
            guard case .success(let url) = result else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if url.path.hasPrefix(NSHomeDirectory()) {
                setError(BackupFolderError.insideApp.message)
                return
            }
            do {
                // Default options: a plain bookmark of a security-scoped URL keeps the scope (same as the music folder).
                let data = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
                defaults.set(data, forKey: Key.bookmark)
                defaults.set(url.lastPathComponent, forKey: Key.folderName)
                folderName = url.lastPathComponent
                setError(nil)
                AppEnvironment.shared.model.showToast("Backup folder: \(url.lastPathComponent)")
            } catch {
                setError("That folder can't be used for backups (\(error.localizedDescription)).")
            }
        }
    }

    func forgetFolder() {
        defaults.removeObject(forKey: Key.bookmark)
        defaults.removeObject(forKey: Key.folderName)
        folderName = nil
        setError(nil)
    }

    private func resolveFolder() throws -> URL {
        guard let data = defaults.data(forKey: Key.bookmark) else { throw BackupFolderError.notChosen }
        var stale = false
        let url: URL
        do { url = try URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) } catch { throw BackupFolderError.unavailable }
        if stale {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let fresh = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) else { throw BackupFolderError.unavailable }
            defaults.set(fresh, forKey: Key.bookmark)
        }
        return url
    }

    // MARK: Back up

    /// "Back up now": into the chosen folder, or through the export sheet when there is none.
    func backUpNow() async {
        guard hasFolder else { await exportViaSheet(); return }
        await run(manual: true)
    }

    /// Daily automatic backup: only with a folder, only when the last one is over 24 h old.
    func autoBackupIfDue() async {
        guard autoEnabled, hasFolder, !busy, BackupSchedule.isDue(last: last?.date, now: Date()) else { return }
        // The app may be going to the background right now: ask iOS for time to finish.
        let task = UIApplication.shared.beginBackgroundTask(withName: "ytp-backup", expirationHandler: nil)
        defer { if task != .invalid { UIApplication.shared.endBackgroundTask(task) } }
        await run(manual: false)
    }

    private func run(manual: Bool) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let opts = try options()
            let folder = try resolveFolder()
            let scoped = folder.startAccessingSecurityScopedResource()
            defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
            let service = makeService()
            let result = try await Task.detached(priority: .utility) { () -> BackupResult in
                let r = try service.create(in: folder, options: opts)
                // Only after the new file is safely there: keep the newest 7 of our own files, delete older ones.
                BackupService.prune(directory: folder)
                return r
            }.value
            record(result, location: folderName ?? folder.lastPathComponent)
            setError(nil)
            if manual { AppEnvironment.shared.model.showToast("Backed up to \(folderName ?? "your folder"), \(Format.bytes(result.size))") }
        } catch {
            let msg = Self.message(for: error)
            setError(msg)
            if manual { AppEnvironment.shared.model.showToast(msg) }
        }
    }

    /// No folder chosen: write the archive to a temp file and offer the iOS save/share sheet.
    private func exportViaSheet() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let opts = try options()
            let service = makeService()
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ytp-export-\(UUID().uuidString)", isDirectory: true)
            let result = try await Task.detached(priority: .userInitiated) { try service.create(in: dir, options: opts) }.value
            BackupPickerPresenter.shared.export(file: result.url) { [self] outcome in
                try? FileManager.default.removeItem(at: dir)
                if case .success = outcome {
                    record(result, location: "Exported with the share sheet")
                    AppEnvironment.shared.model.showToast("Backup saved, \(Format.bytes(result.size))")
                }
            }
        } catch {
            let msg = Self.message(for: error)
            setError(msg)
            AppEnvironment.shared.model.showToast(msg)
        }
    }

    private func record(_ r: BackupResult, location: String) {
        let l = Last(date: Date(), size: r.size, name: r.name, location: location)
        last = l
        defaults.set(try? JSONEncoder().encode(l), forKey: Key.last)
    }

    private func setError(_ message: String?) {
        errorMessage = message
        if let message { defaults.set(message, forKey: Key.error) } else { defaults.removeObject(forKey: Key.error) }
    }

    static func message(for error: Error) -> String {
        if let e = error as? BackupError {
            return e == .passwordRequired ? "Set a backup password, or turn off “Include sign-ins”." : e.userMessage
        }
        if let e = error as? BackupFolderError { return e.message }
        if let e = error as? YTPError { return e.message }
        return error.localizedDescription
    }

    // MARK: First-launch card

    /// The one-time Home card: an empty library (a fresh install) that the user hasn't dismissed.
    var shouldOfferRestoreCard: Bool {
        !defaults.bool(forKey: Key.cardDismissed) && makeService().isLibraryEmpty()
    }

    func dismissRestoreCard() { defaults.set(true, forKey: Key.cardDismissed) }
}
#endif
