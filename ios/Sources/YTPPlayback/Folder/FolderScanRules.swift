import Foundation
import YTPCore

/// Platform-independent rules of the music-folder scanner (spec-playback 4.2); the app's `FolderScanner` walks the
/// files and reads tags with AVFoundation, these decide what to index, which rows changed and which cover applies.
public enum FolderScanRules {
    /// Indexed extensions (web `AUDIO_EXT`).
    public static let audioExtensions: Set<String> = ["mp3", "m4a", "aac", "flac", "ogg", "oga", "opus", "wav", "webm", "aiff", "aif", "caf", "alac"]
    /// What AVPlayer can't open: indexed but flagged unplayable.
    public static let unplayableExtensions: Set<String> = ["ogg", "oga", "opus", "webm"]
    public static let coverExtensions: Set<String> = ["jpg", "jpeg", "png", "webp"]
    public static let progressEvery = 25
    public static let batchSize = 100

    public static func isAudio(_ name: String) -> Bool { audioExtensions.contains(ext(name)) }
    public static func isPlayable(_ name: String) -> Bool { isAudio(name) && !unplayableExtensions.contains(ext(name)) }

    /// Hidden entries are skipped: dot files, `$RECYCLE.BIN`, `System Volume Information`.
    public static func isHidden(_ name: String) -> Bool {
        name.hasPrefix(".") || name == "$RECYCLE.BIN" || name == "System Volume Information"
    }

    /// `cover|folder|front|album|albumart*` `.jpg/.jpeg/.png/.webp`, case-insensitive.
    public static func isCoverFile(_ name: String) -> Bool {
        let e = ext(name)
        guard coverExtensions.contains(e) else { return false }
        let base = String(name.dropLast(e.count + 1)).lowercased()
        return ["cover", "folder", "front", "album"].contains(base) || base.hasPrefix("albumart")
    }

    /// `CD1`, `Disc 2`, `disk3`.
    public static func isDiscFolder(_ name: String) -> Bool {
        let l = name.lowercased()
        for prefix in ["cd", "disc", "disk"] where l.hasPrefix(prefix) {
            let rest = l.dropFirst(prefix.count).drop(while: { $0 == " " })
            return !rest.isEmpty && rest.allSatisfy { $0.isASCII && $0.isNumber }
        }
        return false
    }

    /// The cover for a file in `dir` (relative, `/`-separated): a cover file in the same folder, else (inside a disc
    /// folder) the parent's. `coversByDir` maps a relative folder path to its cover file's relative path.
    public static func cover(forFileIn dir: String, coversByDir: [String: String]) -> String? {
        if let c = coversByDir[dir] { return c }
        let parts = dir.split(separator: "/").map(String.init)
        if let last = parts.last, isDiscFolder(last) {
            return coversByDir[parts.dropLast().joined(separator: "/")]
        }
        return nil
    }

    /// What a scan has to do given the files seen now and the index: re-read new/changed files, drop vanished rows,
    /// and refresh the cover of unchanged rows whose cover file appeared/disappeared (not embedded art).
    public struct Plan: Hashable, Sendable {
        public var reread: [String]
        public var removed: [String]
        public var coverUpdates: [FolderFileRow]
        public var unchanged: Int
    }

    public struct SeenFile: Hashable, Sendable {
        public var path: String
        public var size: Int64
        /// Unix milliseconds.
        public var mtime: Int64
        public init(path: String, size: Int64, mtime: Int64) { self.path = path; self.size = size; self.mtime = mtime }
    }

    public static func plan(seen: [SeenFile], index: [FolderFileRow], coversByDir: [String: String]) -> Plan {
        let byPath = Dictionary(index.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        var reread: [String] = []
        var updates: [FolderFileRow] = []
        var unchanged = 0
        for f in seen {
            guard let row = byPath[f.path], row.size == f.size, row.mtime == f.mtime else {
                reread.append(f.path)
                continue
            }
            unchanged += 1
            if row.cover != "embedded" {
                let c = cover(forFileIn: directory(of: f.path), coversByDir: coversByDir)
                if c != row.cover {
                    var r = row
                    r.cover = c
                    updates.append(r)
                }
            }
        }
        let seenPaths = Set(seen.map(\.path))
        let removed = index.map(\.path).filter { !seenPaths.contains($0) }
        return Plan(reread: reread, removed: removed, coverUpdates: updates, unchanged: unchanged)
    }

    public static func directory(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return "" }
        return String(path[..<slash])
    }

    public static func ext(_ name: String) -> String {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return "" }
        return name[name.index(after: dot)...].lowercased()
    }
}
