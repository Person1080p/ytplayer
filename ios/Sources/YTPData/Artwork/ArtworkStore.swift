import Foundation
import YTPCore

/// The per-album result cache (`artwork_cache`): a found cover, or a miss remembered for a week. Rows made under another
/// order/toggle signature count as absent, so changing the sources re-resolves lazily.
public struct ArtworkStore: Sendable {
    public static let missTTL = 7 * 86400
    public static let hitTTL = 180 * 86400

    public enum Entry: Equatable, Sendable {
        case hit(String, source: ArtworkSourceID)
        case miss
    }

    let db: SQLiteDatabase
    let clock: any Clock

    public init(db: SQLiteDatabase, clock: any Clock) {
        self.db = db; self.clock = clock
        _ = try? db.executeScript("""
            CREATE TABLE IF NOT EXISTS artwork_cache (
                key TEXT PRIMARY KEY, url TEXT, source TEXT, confidence REAL NOT NULL DEFAULT 0,
                sig TEXT NOT NULL, at INTEGER NOT NULL)
            """)
    }

    public func entry(_ key: String, signature: String) -> Entry? {
        guard let r = try? db.queryOne("SELECT url, source, sig, at FROM artwork_cache WHERE key=?1", [key]),
              r[2].text == signature else { return nil }
        let age = clock.unixNow() - Int(r[3].int ?? 0)
        if let url = r[0].text, !url.isEmpty {
            guard age < Self.hitTTL else { return nil }
            return .hit(url, source: r[1].text.flatMap(ArtworkSourceID.init(rawValue:)) ?? .youtube)
        }
        return age < Self.missTTL ? .miss : nil
    }

    public func store(_ key: String, match: ArtworkMatch?, source: ArtworkSourceID?, signature: String) {
        _ = try? db.execute("INSERT OR REPLACE INTO artwork_cache(key,url,source,confidence,sig,at) VALUES(?1,?2,?3,?4,?5,?6)",
                            [key, match?.url, source?.rawValue, match?.confidence ?? 0, signature, clock.unixNow()])
    }

    public func clear() { _ = try? db.execute("DELETE FROM artwork_cache") }

    public func count() -> Int { Int((try? db.queryOne("SELECT COUNT(*) FROM artwork_cache"))?[0].int ?? 0) }
}
