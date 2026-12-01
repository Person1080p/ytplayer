import Foundation
import YTPCore

/// `sync_index` / cursor / mute queries (docs/SYNC.md §4.3, §4.4, §4.8).
public struct SyncStore: Sendable {
    public let db: SQLiteDatabase
    public init(db: SQLiteDatabase) { self.db = db }

    public struct PendingRow: Sendable, Hashable {
        public var entity: String, key: String, seq: Int, changedAt: Int64, deleted: Bool
    }

    public func pendingCount() -> Int {
        Int((try? db.queryOne("SELECT COUNT(*) FROM sync_index WHERE pending = 1"))?[0].int ?? 0)
    }

    public func pending(limit: Int = 200) throws -> [PendingRow] {
        try db.query("SELECT entity, key, seq, changed_at, deleted FROM sync_index WHERE pending = 1 ORDER BY seq LIMIT ?1", [limit]).map {
            PendingRow(entity: $0[0].text ?? "", key: $0[1].text ?? "", seq: Int($0[2].int ?? 0), changedAt: $0[3].int ?? 0, deleted: ($0[4].int ?? 0) != 0)
        }
    }

    /// Clears `pending` only if the row wasn't edited meanwhile (its seq is unchanged).
    public func acknowledge(entity: String, key: String, seq: Int) {
        _ = try? db.execute("UPDATE sync_index SET pending = 0 WHERE entity = ?1 AND key = ?2 AND seq = ?3", [entity, key, seq])
    }

    public func markAllPending() throws { try db.execute("UPDATE sync_index SET pending = 1") }

    public func index(entity: String, key: String) -> (pending: Bool, changedAt: Int64, deleted: Bool)? {
        guard let r = try? db.queryOne("SELECT pending, changed_at, deleted FROM sync_index WHERE entity=?1 AND key=?2", [entity, key]) else { return nil }
        return ((r[0].int ?? 0) != 0, r[1].int ?? 0, (r[2].int ?? 0) != 0)
    }

    public func setMuted(_ on: Bool) throws { try db.execute("UPDATE sync_counter SET muted = ?1 WHERE id = 1", [on ? 1 : 0]) }

    /// Writes the index row of a remote change: no new seq, never pending (§4.4).
    func recordApplied(entity: String, key: String, changedAt: Int64, deleted: Bool, pending: Bool = false) throws {
        try db.execute("""
            INSERT INTO sync_index(entity,key,seq,changed_at,deleted,pending)
            VALUES(?1,?2,(SELECT seq FROM sync_counter WHERE id=1),?3,?4,?5)
            ON CONFLICT(entity,key) DO UPDATE SET changed_at=excluded.changed_at, deleted=excluded.deleted, pending=excluded.pending
            """, [entity, key, changedAt, deleted ? 1 : 0, pending ? 1 : 0])
    }

    /// Runs `body` with the triggers muted, inside one transaction (a crash rolls the flag back).
    @discardableResult
    public func muted<T>(_ body: () throws -> T) throws -> T {
        try db.transaction {
            try setMuted(true)
            let r = try body()
            try setMuted(false)
            return r
        }
    }

    public func pruneTombstones(nowMs: Int64) {
        _ = try? db.execute("DELETE FROM sync_index WHERE deleted=1 AND pending=0 AND changed_at < ?1", [nowMs - 30 * 86_400_000])
    }
}
