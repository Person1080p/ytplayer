import Foundation
import YTPCore

/// One timed line. `time` is seconds from the start of the song (already including the LRC `[offset:]`).
public struct LyricLine: Codable, Hashable, Sendable {
    public var time: Double
    public var text: String
    public init(time: Double, text: String) { self.time = time; self.text = text }
}

public enum LyricsSourceKind: String, Codable, Sendable { case lrclib, youtubeMusic }

/// Lyrics of one song: timed `lines` (synced) or plain text.
public struct Lyrics: Codable, Hashable, Sendable {
    public var lines: [LyricLine]
    public var plain: String?
    public var source: LyricsSourceKind
    /// The credit shown under the lyrics ("Lyrics: LRCLIB", or YouTube Music's "Source: …" line).
    public var credit: String

    public init(lines: [LyricLine] = [], plain: String? = nil, source: LyricsSourceKind, credit: String) {
        self.lines = lines; self.plain = plain; self.source = source; self.credit = credit
    }

    public var isSynced: Bool { !lines.isEmpty }
    /// Plain text to show when there are no timed lines (or the user prefers unsynced).
    public var plainText: String { plain ?? lines.map(\.text).joined(separator: "\n") }
}

public enum LyricsResult: Sendable, Equatable {
    case found(Lyrics)
    case notFound
    /// The network (or the source) could not be reached; nothing was cached.
    case offline
}

/// What providers look up.
public struct LyricsQuery: Hashable, Sendable {
    public var videoId: String
    public var title: String
    public var artist: String
    public var album: String?
    public var duration: Int?
    public init(videoId: String, title: String, artist: String, album: String? = nil, duration: Int? = nil) {
        self.videoId = videoId; self.title = title; self.artist = artist; self.album = album; self.duration = duration
    }
    public init(track: Track) {
        self.init(videoId: track.videoId, title: track.title, artist: track.artist, album: track.album, duration: track.duration)
    }
}

/// A lyrics source. `nil` = this source has nothing; throws for transport failures (the service treats those as offline).
public protocol LyricsProvider: Sendable {
    func lyrics(for query: LyricsQuery) async throws -> Lyrics?
}

public enum LyricsLookup {
    /// Index of the line being sung at `time` (the last line whose timestamp is <= time), nil before the first line.
    /// Binary search; `lines` must be sorted by time.
    public static func currentLine(in lines: [LyricLine], at time: Double) -> Int? {
        var lo = 0, hi = lines.count - 1, found: Int?
        while lo <= hi {
            let mid = (lo + hi) / 2
            if lines[mid].time <= time { found = mid; lo = mid + 1 } else { hi = mid - 1 }
        }
        return found
    }
}
