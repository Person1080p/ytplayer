#if os(iOS)
import Foundation
import SwiftUI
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

    /// Opens access to a picked folder. Access stays open for the life of the process, because the scanner and the
    /// player read the files after the picker returns (the persistent grant is the bookmark the folder service saves).
    static func openFolder(_ url: URL) {
        _ = url.startAccessingSecurityScopedResource()
    }

    static let importTypes: [UTType] = [.item]
    static let csvTypes: [UTType] = [.commaSeparatedText, .plainText, .data]
}
#endif
