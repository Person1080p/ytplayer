import Foundation
import YTPCore

/// The device music folder as a library (index in `folder_files`, picks in `folder_picks`; spec-playback 4.2).
/// The app's scanner (agent B, `FolderAccess`) writes the index. `stream(for:)` is not used for the folder:
/// the engine resolves `LibraryItem.relativePath` against `FolderAccess.rootURL()`.
public final class FolderLibrary: LibrarySource, FolderIndexStore, @unchecked Sendable {
    public let id: LibrarySourceId = .local
    let db: SQLiteDatabase
    let settings: any KeyValueStore
    private let cacheLock = NSLock()
    /// In-memory cache of playable folder rows so `findItem` doesn't full-scan SQLite on every track start.
    private var cachedPlayable: [FolderFileRow]?

    public init(db: SQLiteDatabase, settings: any KeyValueStore) { self.db = db; self.settings = settings }

    private func invalidateCache() { cacheLock.withLock { cachedPlayable = nil } }

    static let columns = "path,id,title,artist,album_artist,album,duration,codec,size,mtime,norm_title,norm_artist,cover,playable"

    static func row(_ r: SQLRow) -> FolderFileRow? {
        guard let path = r[0].text, let id = r[1].text else { return nil }
        return FolderFileRow(path: path, id: id, title: r[2].text ?? "", artist: r[3].text ?? "", albumArtist: r[4].text, album: r[5].text,
                             duration: r[6].int.map { Int($0) }, codec: r[7].text, size: r[8].int ?? 0, mtime: r[9].int ?? 0,
                             normTitle: r[10].text ?? "", normArtist: r[11].text ?? "", cover: r[12].text, playable: r[13].int != 0)
    }

    static func track(_ r: FolderFileRow) -> Track {
        Track(videoId: r.id, title: r.title, artist: r.artist, album: r.album, duration: r.duration,
              thumbnail: r.cover == nil ? nil : "ytp-folder://" + r.id)
    }

    static func item(_ r: FolderFileRow) -> LibraryItem {
        LibraryItem(source: .local, itemId: String(r.id.dropFirst(MediaID.localPrefix.count)), title: r.title, artist: r.artist,
                    albumArtist: r.albumArtist, album: r.album, duration: r.duration, codec: r.codec, relativePath: r.path,
                    thumbnail: r.cover == nil ? nil : "ytp-folder://" + r.id)
    }

    // MARK: FolderIndexStore

    public func rows() -> [FolderFileRow] {
        ((try? db.query("SELECT \(Self.columns) FROM folder_files ORDER BY path")) ?? []).compactMap(Self.row)
    }

    public func row(id: String) -> FolderFileRow? {
        (try? db.queryOne("SELECT \(Self.columns) FROM folder_files WHERE id=?1 ORDER BY playable DESC LIMIT 1", [id])).flatMap(Self.row)
    }

    public func upsert(_ rows: [FolderFileRow]) {
        guard !rows.isEmpty else { return }
        _ = try? db.transaction {
            for r in rows {
                try db.execute("""
                    INSERT INTO folder_files(\(Self.columns)) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14)
                    ON CONFLICT(path) DO UPDATE SET id=excluded.id, title=excluded.title, artist=excluded.artist,
                      album_artist=excluded.album_artist, album=excluded.album, duration=excluded.duration, codec=excluded.codec,
                      size=excluded.size, mtime=excluded.mtime, norm_title=excluded.norm_title, norm_artist=excluded.norm_artist,
                      cover=excluded.cover, playable=excluded.playable
                    """, [r.path, r.id, r.title, r.artist, r.albumArtist, r.album, r.duration, r.codec, r.size, r.mtime,
                          r.normTitle, r.normArtist, r.cover, r.playable])
            }
        }
        invalidateCache()
    }

    public func remove(paths: [String]) {
        guard !paths.isEmpty else { return }
        _ = try? db.transaction {
            for p in paths { try db.execute("DELETE FROM folder_files WHERE path=?1", [p]) }
        }
        invalidateCache()
    }

    public func removeAll() {
        _ = try? db.execute("DELETE FROM folder_files")
        _ = try? db.execute("DELETE FROM folder_picks")
        invalidateCache()
    }

    public func pick(for videoId: String) -> FolderPick? {
        guard let r = try? db.queryOne("SELECT mode, id FROM folder_picks WHERE video_id=?1", [videoId]), let mode = r[0].text else { return nil }
        if mode == "picked", let id = r[1].text { return .picked(id: id) }
        return .off
    }

    public func setPick(_ pick: FolderPick?, for videoId: String) {
        switch pick {
        case .none: _ = try? db.execute("DELETE FROM folder_picks WHERE video_id=?1", [videoId])
        case .off?: _ = try? db.execute("INSERT OR REPLACE INTO folder_picks(video_id, mode, id) VALUES(?1,'off',NULL)", [videoId])
        case .picked(let id)?: _ = try? db.execute("INSERT OR REPLACE INTO folder_picks(video_id, mode, id) VALUES(?1,'picked',?2)", [videoId, id])
        }
    }

    public func randomRows(_ count: Int) -> [FolderFileRow] {
        guard count > 0 else { return [] }
        return ((try? db.query("SELECT \(Self.columns) FROM folder_files WHERE playable=1 ORDER BY RANDOM() LIMIT ?1", [count])) ?? []).compactMap(Self.row)
    }

    // MARK: LibrarySource

    public func isReady() async -> Bool {
        guard let b = settings.string(SettingsKey.folderBookmark), !b.isEmpty else { return false }
        return ((try? db.queryOne("SELECT COUNT(*) FROM folder_files"))?[0].int ?? 0) > 0
    }

    private func playableRows() -> [FolderFileRow] {
        if let hit = cacheLock.withLock({ cachedPlayable }) { return hit }
        let loaded = ((try? db.query("SELECT \(Self.columns) FROM folder_files WHERE playable=1 ORDER BY path")) ?? []).compactMap(Self.row)
        cacheLock.withLock { cachedPlayable = loaded }
        return loaded
    }

    public func search(_ query: String, limit: Int) async throws -> [Track] {
        let nq = Matching.normalize(query)
        let words = nq.split(separator: " ").map(String.init)
        guard !words.isEmpty else { return [] }
        var hits: [(FolderFileRow, Int)] = []
        for r in playableRows() {
            let hay = [r.normTitle, Matching.normalize(r.artist), Matching.normalize(r.albumArtist ?? ""), Matching.normalize(r.album ?? "")].joined(separator: " ")
            guard words.allSatisfy({ hay.contains($0) }) else { continue }
            let score = r.normTitle == nq ? 3 : r.normTitle.hasPrefix(nq) ? 2 : r.normTitle.contains(nq) ? 1 : 0
            hits.append((r, score))
        }
        hits.sort { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.title.localizedCaseInsensitiveCompare($1.0.title) == .orderedAscending }
        var seen = Set<String>()
        return hits.compactMap { seen.insert($0.0.id).inserted ? Self.track($0.0) : nil }.prefix(limit).map { $0 }
    }

    func candidates(_ track: Track) -> [(row: FolderFileRow, score: Double)] {
        Matching.folderCandidates(playableRows(), for: Matching.Want(track))
    }

    private func wantRow(_ track: Track) -> Matching.Want {
        if MediaID.isLocalId(track.videoId), let r = row(id: track.videoId) {
            return Matching.Want(title: r.title, artist: r.artist, album: r.album, duration: r.duration)
        }
        return Matching.Want(track)
    }

    public func choice(for track: Track) async throws -> LibraryChoice {
        let pick = self.pick(for: track.videoId)
        let want = wantRow(track)
        let all = Matching.folderCandidates(playableRows(), for: want)
        var seen = Set<String>()
        let cands = all.filter { $0.score >= 0.5 && seen.insert($0.row.id).inserted }.prefix(30).map {
            LibraryChoice.Candidate(track: Self.track($0.row), score: $0.score, live: Matching.looksLive(title: $0.row.title, album: $0.row.album))
        }
        var mode = LibraryChoice.Mode.auto
        var current: String?
        switch pick {
        case .off?: mode = .off
        case .picked(let id)?: mode = .picked; current = String(id.dropFirst(MediaID.localPrefix.count))
        case nil: current = all.first { $0.score >= Matching.matchThreshold }.map { String($0.row.id.dropFirst(MediaID.localPrefix.count)) }
        }
        return LibraryChoice(mode: mode, current: current, candidates: Array(cands))
    }

    public func setMatch(videoId: String, itemId: String) async throws -> Track {
        let full = itemId.hasPrefix(MediaID.localPrefix) ? itemId : MediaID.localPrefix + itemId
        guard let r = row(id: full) else { throw YTPError.badRequest("That file isn't in the music folder any more") }
        setPick(.picked(id: r.id), for: videoId)
        return Self.track(r)
    }

    public func clearMatch(videoId: String, mode: LibraryChoice.Mode) async throws {
        switch mode {
        case .off: setPick(.off, for: videoId)
        case .auto, .picked: setPick(nil, for: videoId)
        }
    }

    public func findItem(for track: Track) async throws -> LibraryItem? {
        if MediaID.isLocalId(track.videoId) { return row(id: track.videoId).map(Self.item) }
        switch pick(for: track.videoId) {
        case .off?: return nil
        case .picked(let id)?: return row(id: id).map(Self.item)
        case nil: return candidates(track).first { $0.score >= Matching.matchThreshold }.map { Self.item($0.row) }
        }
    }

    public func stream(for item: LibraryItem, budgetKbps: Int?) async throws -> LibraryStream {
        throw YTPError.unavailable("Music folder files are opened by the player")
    }
}
