#if os(iOS)
import Foundation
import SwiftUI
import UIKit
import YTPCore
import UniformTypeIdentifiers

/// Helpers around `.fileImporter` (which wraps `UIDocumentPickerViewController`).
enum DocumentPicker {
    struct PickedFile {
        var name: String
        var data: Data
        var size: Int { data.count }
    }

    /// Reads a security-scoped file chosen in the picker.
    static func read(_ url: URL) throws -> PickedFile {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        return PickedFile(name: url.lastPathComponent, data: data)
    }

    static let importTypes: [UTType] = [.item]
    static let csvTypes: [UTType] = [.commaSeparatedText, .plainText, .data]
}

/// Presents the Files folder picker straight from UIKit (`forOpeningContentTypes: [.folder]`, `asCopy: false`).
/// SwiftUI's `.fileImporter` is unreliable for this: with more than one `.fileImporter` in the same screen only one
/// of them works, and "Open" then closes the sheet without calling back. The delegate is kept alive here, because a
/// picker's delegate is weak and would otherwise be gone before the callback.
@MainActor
final class FolderPickerPresenter: NSObject, UIDocumentPickerDelegate {
    static let shared = FolderPickerPresenter()
    private var onPick: ((Result<URL, Error>) -> Void)?
    private var picker: UIDocumentPickerViewController?

    /// `completion` runs on the main actor with the security-scoped folder URL, or the reason nothing was picked.
    func present(completion: @escaping @MainActor (Result<URL, Error>) -> Void) {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
        picker.allowsMultipleSelection = false
        picker.shouldShowFileExtensions = true
        picker.delegate = self
        self.picker = picker
        onPick = { result in MainActor.assumeIsolated { completion(result) } }
        guard let top = Self.topViewController() else {
            finish(.failure(YTPError.badRequest("The folder picker couldn't open. Try again.")))
            return
        }
        top.present(picker, animated: true)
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
        let done = onPick
        onPick = nil
        picker = nil
        done?(result)
    }

    private static func topViewController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive } ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        var top = scene?.windows.first(where: \.isKeyWindow)?.rootViewController ?? scene?.windows.first?.rootViewController
        while let next = top?.presentedViewController { top = next }
        return top
    }
}
#endif
