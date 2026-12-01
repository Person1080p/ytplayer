import Foundation

/// Which folder is the local library: one the user picked (security-scoped bookmark) or the app's own `Documents`
/// folders, which need no permission. In the app's-folder mode the scan root is Documents and only the listed
/// top-level folders are read (`Music`, and `Cache` when the visible cache is included).
public enum FolderMode: Hashable, Sendable {
    case picked
    case appFolder(includeCache: Bool)

    public static let musicFolderName = "Music"
    public static let cacheFolderName = "Cache"

    /// Value kept in settings (`folder.mode`); a missing or unknown value is `.picked`.
    public var stored: String {
        switch self {
        case .picked: return "picked"
        case .appFolder(let c): return c ? "app+cache" : "app"
        }
    }

    public init(stored: String?) {
        switch stored {
        case "app": self = .appFolder(includeCache: false)
        case "app+cache": self = .appFolder(includeCache: true)
        default: self = .picked
        }
    }

    /// Top-level folders of the scan root that are read; nil = everything (a picked folder).
    public var includedTopLevel: Set<String>? {
        switch self {
        case .picked: return nil
        case .appFolder(let c): return c ? [Self.musicFolderName, Self.cacheFolderName] : [Self.musicFolderName]
        }
    }

    /// Whether the file at this path (relative to the root) is read. Only files inside an included top-level folder.
    public static func isIncluded(relativePath: String, topLevel: Set<String>?) -> Bool {
        guard let topLevel else { return true }
        let parts = relativePath.split(separator: "/", maxSplits: 1)
        guard parts.count == 2 else { return false }
        return topLevel.contains(String(parts[0]))
    }

    /// iCloud Drive placeholder `.Name.icloud` -> the real file name `Name`; nil for any other name.
    public static func placeholderTarget(_ name: String) -> String? {
        guard name.hasPrefix("."), name.hasSuffix(".icloud"), name.count > 8 else { return nil }
        return String(name.dropFirst().dropLast(".icloud".count))
    }
}
