#if os(iOS)
import Foundation
import UIKit
import UniformTypeIdentifiers
import YTPCore
import YTPData

extension UTType {
    /// `com.ytp.music.backup` (exported in Info.plist, conforms to public.zip-archive, extension `ytpbackup`).
    static let ytpBackup = UTType("com.ytp.music.backup") ?? UTType(filenameExtension: BackupFormat.fileExtension, conformingTo: .zip) ?? .zip
}

@MainActor
enum BackupUI {
    static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        var top = scene?.windows.first(where: \.isKeyWindow)?.rootViewController ?? scene?.windows.first?.rootViewController
        while let next = top?.presentedViewController { top = next }
        return top
    }
}

/// UIKit document pickers for backups (open a `.ytpbackup`; export one through the share/save sheet). Like
/// `FolderPickerPresenter` it avoids SwiftUI's `.fileImporter`, and it keeps the delegate alive (a picker's delegate is weak).
@MainActor
final class BackupPickerPresenter: NSObject, UIDocumentPickerDelegate {
    static let shared = BackupPickerPresenter()
    private var onDone: ((Result<URL, Error>) -> Void)?
    private var picker: UIDocumentPickerViewController?

    /// Opens a backup in place (a security-scoped URL; the caller starts and stops access).
    func openBackup(completion: @escaping @MainActor (Result<URL, Error>) -> Void) {
        let p = UIDocumentPickerViewController(forOpeningContentTypes: [.ytpBackup, .zip, .data], asCopy: false)
        p.allowsMultipleSelection = false
        p.shouldShowFileExtensions = true
        present(p, completion: completion)
    }

    /// Saves a copy of `file` where the user chooses (iCloud Drive, Files, AirDrop through the share row).
    func export(file: URL, completion: @escaping @MainActor (Result<URL, Error>) -> Void) {
        let p = UIDocumentPickerViewController(forExporting: [file], asCopy: true)
        p.shouldShowFileExtensions = true
        present(p, completion: completion)
    }

    private func present(_ p: UIDocumentPickerViewController, completion: @escaping @MainActor (Result<URL, Error>) -> Void) {
        p.delegate = self
        picker = p
        onDone = { result in MainActor.assumeIsolated { completion(result) } }
        guard let top = BackupUI.topViewController() else {
            finish(.failure(YTPError.badRequest("The file picker couldn't open. Try again.")))
            return
        }
        top.present(p, animated: true)
    }

    nonisolated func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        MainActor.assumeIsolated {
            if let url = urls.first { finish(.success(url)) } else { finish(.failure(CancellationError())) }
        }
    }

    nonisolated func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        MainActor.assumeIsolated { finish(.failure(CancellationError())) }
    }

    private func finish(_ result: Result<URL, Error>) {
        let done = onDone
        onDone = nil
        picker = nil
        done?(result)
    }
}

/// Device-only preferences that live outside SQLite: every `ytp.`-prefixed UserDefaults key with a plain value.
/// (The backup feature's own settings use the `backup.` prefix, so a restore never overwrites them.)
struct UserDefaultsBackupPrefs: BackupPrefsStore {
    static let prefix = "ytp."

    func exportPrefs() -> [String: JSONValue] {
        var out: [String: JSONValue] = [:]
        for (k, v) in UserDefaults.standard.dictionaryRepresentation() where k.hasPrefix(Self.prefix) {
            if let b = v as? Bool { out[k] = .bool(b) }
            else if let n = v as? NSNumber { out[k] = .number(n.doubleValue) }
            else if let s = v as? String { out[k] = .string(s) }
        }
        return out
    }

    func importPrefs(_ values: [String: JSONValue], overwrite: Bool) {
        let d = UserDefaults.standard
        for (k, v) in values where k.hasPrefix(Self.prefix) && (overwrite || d.object(forKey: k) == nil) {
            switch v {
            case .bool(let b): d.set(b, forKey: k)
            case .number(let n): d.set(n, forKey: k)
            case .string(let s): d.set(s, forKey: k)
            default: break
            }
        }
    }
}
#endif
