import Foundation
import YTPCore

/// The low-level stores, opened first at launch because YTPYouTube needs `settings` and `responseCache`
/// before `DataServices` can be built (DataServices needs YTPYouTube's API).
public final class DataStore: Sendable {
    public let db: SQLiteDatabase
    public let settings: SettingsRepository
    public let responseCache: ResponseCacheRepository
    public let tracks: TrackRepository
    public let clock: any Clock

    /// `url == nil` → in-memory (tests).
    public init(url: URL?, clock: any Clock = SystemClock()) throws {
        if let url {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        let db = try SQLiteDatabase(path: url?.path)
        try Schema.migrate(db)
        self.db = db
        self.clock = clock
        settings = SettingsRepository(db: db)
        responseCache = ResponseCacheRepository(db: db)
        tracks = TrackRepository(db: db, clock: clock)
    }
}
