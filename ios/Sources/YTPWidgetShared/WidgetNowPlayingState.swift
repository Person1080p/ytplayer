import Foundation

/// Compact snapshot of the currently playing song written by the main app and read by the Home Screen,
/// Lock Screen and Control Center widgets. Kept small so widget reloads stay well under the extension memory cap.
public struct WidgetNowPlayingState: Codable, Equatable, Sendable {
    public var title: String
    public var artist: String
    public var album: String?
    public var videoId: String?
    public var isPlaying: Bool
    public var hasQueue: Bool
    public var queueIndex: Int
    public var queueCount: Int
    public var sourceLabel: String?
    public var durationSeconds: Int
    public var updatedAt: TimeInterval
    /// Bumped whenever `widget-art.jpg` is rewritten so SwiftUI views refresh the cached image cleanly.
    public var artworkVersion: Int
    public var hasArtwork: Bool

    public init(
        title: String = "",
        artist: String = "",
        album: String? = nil,
        videoId: String? = nil,
        isPlaying: Bool = false,
        hasQueue: Bool = false,
        queueIndex: Int = 0,
        queueCount: Int = 0,
        sourceLabel: String? = nil,
        durationSeconds: Int = 0,
        updatedAt: TimeInterval = 0,
        artworkVersion: Int = 0,
        hasArtwork: Bool = false
    ) {
        self.title = title
        self.artist = artist
        self.album = album
        self.videoId = videoId
        self.isPlaying = isPlaying
        self.hasQueue = hasQueue
        self.queueIndex = queueIndex
        self.queueCount = queueCount
        self.sourceLabel = sourceLabel
        self.durationSeconds = durationSeconds
        self.updatedAt = updatedAt
        self.artworkVersion = artworkVersion
        self.hasArtwork = hasArtwork
    }

    public static let empty = WidgetNowPlayingState()

    public static let preview = WidgetNowPlayingState(
        title: "Oblivion",
        artist: "Grimes",
        album: "Visions",
        videoId: "JtH68PJIQLE",
        isPlaying: true,
        hasQueue: true,
        queueIndex: 2,
        queueCount: 18,
        sourceLabel: "YouTube",
        durationSeconds: 251,
        updatedAt: 1_765_000_000,
        artworkVersion: 1,
        hasArtwork: false
    )

    public var isEmpty: Bool {
        title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var displayTitle: String {
        isEmpty ? "YTP Music" : title
    }

    public var displaySubtitle: String {
        if isEmpty { return "Tap to start listening" }
        let trimmed = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "YTP Music" : trimmed
    }

    public var queuePositionLabel: String? {
        guard queueCount > 0 else { return nil }
        return "\(min(queueIndex + 1, queueCount))/\(queueCount)"
    }
}

/// Deep links shared between widgets and the host app.
public enum WidgetDeepLinks {
    public static let nowPlayingURL = URL(string: "ytp://nowplaying")!
    public static let homeURL = URL(string: "ytp://home")!
}

/// App Group file store shared between `YTP.app` and `PlugIns/YTPWidgets.appex`.
///
/// Sideloading note (KravaSign / AltStore / SideStore): re-signers often rewrite the app bundle identifier
/// (e.g. `com.ytp.music` -> `com.user.ytp`) and map the App Group to `group.<newBundleID>`. We derive the
/// candidate App Group ID dynamically from `Bundle.main.bundleIdentifier` (stripping the extension suffix
/// when running inside `.appex`) and fall back to `group.com.ytp.music`. If a signer drops App Groups
/// altogether, reads/writes fail gracefully without crashing and interactive `AudioPlaybackIntent` buttons
/// continue to work in the main app process.
public enum WidgetSharedStore {
    public static let defaultBundleID = "com.ytp.music"
    public static let stateFileName = "widget-state.json"
    public static let artworkFileName = "widget-art.jpg"

    /// Extracts the host app's bundle identifier from either the main app or a nested `.appex`.
    public static func mainAppBundleIdentifier(from bundleID: String?, isExtension: Bool) -> String {
        guard let raw = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return defaultBundleID
        }
        guard isExtension else { return raw }
        let parts = raw.split(separator: ".")
        guard parts.count > 2 else { return raw }
        return parts.dropLast().joined(separator: ".")
    }

    /// Ordered App Group identifiers to probe for the shared container.
    public static func candidateAppGroupIDs(bundleID: String?, isExtension: Bool) -> [String] {
        let mainID = mainAppBundleIdentifier(from: bundleID, isExtension: isExtension)
        let derived = "group.\(mainID)"
        let fallback = "group.\(defaultBundleID)"
        return derived == fallback ? [derived] : [derived, fallback]
    }

    public static func sharedContainerURL(
        fileManager: FileManager = .default,
        bundle: Bundle = .main
    ) -> URL? {
        #if os(iOS)
        let isExtension = bundle.bundleURL.pathExtension.lowercased() == "appex"
        for groupID in candidateAppGroupIDs(bundleID: bundle.bundleIdentifier, isExtension: isExtension) {
            if let url = fileManager.containerURL(forSecurityApplicationGroupIdentifier: groupID) {
                return url
            }
        }
        return nil
        #else
        return nil
        #endif
    }

    @discardableResult
    public static func saveState(_ state: WidgetNowPlayingState, to container: URL? = nil) -> Bool {
        guard let dir = container ?? sharedContainerURL() else { return false }
        let url = dir.appendingPathComponent(stateFileName)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(state)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    public static func loadState(from container: URL? = nil) -> WidgetNowPlayingState? {
        guard let dir = container ?? sharedContainerURL() else { return nil }
        let url = dir.appendingPathComponent(stateFileName)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(WidgetNowPlayingState.self, from: data)
    }

    @discardableResult
    public static func saveArtworkData(_ data: Data?, to container: URL? = nil) -> Bool {
        guard let dir = container ?? sharedContainerURL() else { return false }
        let url = dir.appendingPathComponent(artworkFileName)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if let data, !data.isEmpty {
                try data.write(to: url, options: .atomic)
            } else if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
            return true
        } catch {
            return false
        }
    }

    public static func loadArtworkData(from container: URL? = nil) -> Data? {
        guard let dir = container ?? sharedContainerURL() else { return nil }
        let url = dir.appendingPathComponent(artworkFileName)
        return try? Data(contentsOf: url)
    }
}
