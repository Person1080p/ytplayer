import Foundation

/// One-time move of the audio cache from `Application Support/YTP/audio-cache` to the visible `Documents/Cache`.
/// Moves (renames, never copies), one file at a time, so it is crash-safe and idempotent: a run that died half-way
/// is finished by the next one, and a file already at the destination just drops its leftover source.
public enum CacheMigration {
    /// Returns how many files were moved. Leftover partial downloads (`.part`, `.tmp`, hidden folders) are deleted,
    /// then the legacy folder is removed once nothing else is in it.
    @discardableResult
    public static func migrate(from legacy: URL, to directory: URL) -> Int {
        let fm = FileManager.default
        guard fm.fileExists(atPath: legacy.path), legacy.standardizedFileURL != directory.standardizedFileURL else { return 0 }
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        var moved = 0
        moved += moveFiles(in: legacy, to: directory)
        moved += moveFiles(in: legacy.appendingPathComponent(CacheNaming.legacyPinnedDirectoryName, isDirectory: true),
                           to: directory.appendingPathComponent(CacheNaming.pinnedDirectoryName, isDirectory: true))
        // Only now that every song is across: unfinished downloads and the old folder go.
        if let names = try? fm.contentsOfDirectory(atPath: legacy.path) {
            for name in names where isSong(name) == false { try? fm.removeItem(at: legacy.appendingPathComponent(name)) }
        }
        let pinned = legacy.appendingPathComponent(CacheNaming.legacyPinnedDirectoryName, isDirectory: true)
        if let rest = try? fm.contentsOfDirectory(atPath: pinned.path), rest.allSatisfy({ !isSong($0) }) { try? fm.removeItem(at: pinned) }
        if let rest = try? fm.contentsOfDirectory(atPath: legacy.path), rest.isEmpty { try? fm.removeItem(at: legacy) }
        return moved
    }

    private static func isSong(_ name: String) -> Bool { CacheNaming.cachedId(fileName: name) != nil }

    private static func moveFiles(in source: URL, to dest: URL) -> Int {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: source.path) else { return 0 }
        var moved = 0
        for name in names where isSong(name) {
            let from = source.appendingPathComponent(name)
            let to = dest.appendingPathComponent(name)
            try? fm.createDirectory(at: dest, withIntermediateDirectories: true)
            if fm.fileExists(atPath: to.path) {
                try? fm.removeItem(at: from)   // an earlier, interrupted run already moved it
            } else if (try? fm.moveItem(at: from, to: to)) != nil {
                moved += 1
            }
        }
        return moved
    }
}
