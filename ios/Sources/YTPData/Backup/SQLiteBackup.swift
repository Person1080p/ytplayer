import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

/// The sqlite3 online backup API between two open connections. One `step(-1)` under both connection locks copies the
/// whole database as a single consistent snapshot (writers on the source wait for it; a raw copy of a live WAL file
/// could miss the `-wal` contents). Used to take the snapshot and to replace the live database in place.
enum SQLiteBackup {
    static func copy(from source: SQLiteDatabase, to destination: SQLiteDatabase) throws {
        try source.withHandle { s in
            try destination.withHandle { d in
                guard let b = sqlite3_backup_init(d, "main", s, "main") else {
                    throw SQLiteError(code: sqlite3_errcode(d), message: String(cString: sqlite3_errmsg(d)))
                }
                var rc = SQLITE_OK
                var tries = 0
                repeat {
                    rc = sqlite3_backup_step(b, -1)
                    if rc == SQLITE_BUSY || rc == SQLITE_LOCKED { tries += 1; sqlite3_sleep(100) }
                } while (rc == SQLITE_BUSY || rc == SQLITE_LOCKED) && tries < 50
                let fin = sqlite3_backup_finish(b)
                guard rc == SQLITE_DONE, fin == SQLITE_OK else {
                    let code = rc == SQLITE_DONE ? fin : rc
                    throw SQLiteError(code: code, message: String(cString: sqlite3_errmsg(d)))
                }
            }
        }
    }
}
