import Foundation
import YTPCore

/// Backup file layout (a zip, STORE-only): `manifest.json`, `ytp.sqlite3`, `prefs.json`, optional `secrets.enc`.
public enum BackupFormat {
    /// Bump when the layout changes incompatibly; older apps then refuse the file with a clear message.
    public static let version = 1
    public static let fileExtension = "ytpbackup"
    public static let namePrefix = "YTP Backup "
    public static let manifestName = "manifest.json"
    public static let databaseName = "ytp.sqlite3"
    public static let prefsName = "prefs.json"
    public static let secretsName = "secrets.enc"
    public static let keepNewest = 7
    public static let autoInterval: TimeInterval = 24 * 3600
    /// The Keychain item that holds the backup password for automatic backups (never a plain-text setting).
    public static let passwordSecretKey = "backup.password"

    /// `YTP Backup 2026-12-02 1415.ytpbackup`, in `timeZone` (local by default).
    public static func fileName(for date: Date, timeZone: TimeZone = .current) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        return String(format: "\(namePrefix)%04d-%02d-%02d %02d%02d.\(fileExtension)", c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0)
    }

    /// True for the files this app writes (`YTP Backup YYYY-MM-DD HHmm[ n].ytpbackup`); pruning touches nothing else.
    public static func isOurs(_ name: String) -> Bool {
        guard name.hasPrefix(namePrefix), name.hasSuffix("." + fileExtension) else { return false }
        let mid = name.dropFirst(namePrefix.count).dropLast(fileExtension.count + 1)
        let parts = mid.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3 else { return false }
        let date = parts[0].split(separator: "-")
        guard date.count == 3, date[0].count == 4, date[1].count == 2, date[2].count == 2, date.allSatisfy({ $0.allSatisfy(\.isNumber) }) else { return false }
        guard parts[1].count == 4, parts[1].allSatisfy(\.isNumber) else { return false }
        if parts.count == 3 { return !parts[2].isEmpty && parts[2].allSatisfy(\.isNumber) }
        return true
    }
}

public struct BackupManifest: Codable, Hashable, Sendable {
    public var format: Int
    public var appVersion: String
    public var appBuild: String
    public var schemaVersion: Int
    /// Unix seconds.
    public var createdAt: Int
    public var profiles: [String]
    public var counts: [String: Int]
    /// Audio-cache song ids at backup time (the files themselves are not in the backup).
    public var cachedVideoIds: [String]
    public var hasSecrets: Bool

    public init(format: Int = BackupFormat.version, appVersion: String, appBuild: String, schemaVersion: Int, createdAt: Int,
                profiles: [String], counts: [String: Int], cachedVideoIds: [String], hasSecrets: Bool) {
        self.format = format; self.appVersion = appVersion; self.appBuild = appBuild; self.schemaVersion = schemaVersion
        self.createdAt = createdAt; self.profiles = profiles; self.counts = counts; self.cachedVideoIds = cachedVideoIds
        self.hasSecrets = hasSecrets
    }
}

/// `prefs.json`: device-only preferences that live outside SQLite (UserDefaults on iOS).
public struct BackupPrefsFile: Codable, Hashable, Sendable {
    public var version: Int = 1
    public var values: [String: JSONValue]
    public init(values: [String: JSONValue]) { self.values = values }
}

public protocol BackupPrefsStore: Sendable {
    func exportPrefs() -> [String: JSONValue]
    /// `overwrite == false` only fills keys that aren't set yet (merge).
    func importPrefs(_ values: [String: JSONValue], overwrite: Bool)
}

public struct NoBackupPrefs: BackupPrefsStore {
    public init() {}
    public func exportPrefs() -> [String: JSONValue] { [:] }
    public func importPrefs(_ values: [String: JSONValue], overwrite: Bool) {}
}

/// Seals the secrets with a password (iOS: PBKDF2-SHA256 → AES-GCM; Linux tests: a fake).
public protocol BackupCrypto: Sendable {
    func seal(_ plaintext: Data, password: String) throws -> Data
    /// Throws `BackupError.wrongPassword` when the password doesn't open it.
    func open(_ sealed: Data, password: String) throws -> Data
}

public enum BackupError: Error, Equatable, Sendable {
    case notABackup
    case manifestInvalid
    case unsupportedFormat(Int)
    case newerSchema(Int)
    case missingDatabase
    case damagedDatabase(String)
    case passwordRequired
    case wrongPassword
    case noSecrets
    case writeFailed(String)

    public var userMessage: String {
        switch self {
        case .notABackup: return "That file isn't a YTP Music backup."
        case .manifestInvalid: return "That backup is damaged (its manifest can't be read)."
        case .unsupportedFormat: return "That backup was made by a newer version of YTP Music. Update the app first."
        case .newerSchema: return "That backup is from a newer version of YTP Music. Update the app first."
        case .missingDatabase: return "That backup has no library in it."
        case .damagedDatabase(let d): return "That backup is damaged (\(d))."
        case .passwordRequired: return "Enter the backup password."
        case .wrongPassword: return "That password doesn't open the backup's sign-ins."
        case .noSecrets: return "That backup has no sign-ins."
        case .writeFailed(let d): return "The backup couldn't be written (\(d))."
        }
    }
}

public struct BackupOptions: Sendable {
    public var includeSecrets: Bool
    public var password: String?
    public init(includeSecrets: Bool = false, password: String? = nil) { self.includeSecrets = includeSecrets; self.password = password }
}

public struct BackupResult: Sendable {
    public var url: URL
    public var name: String
    public var size: Int64
    public var manifest: BackupManifest
}

/// When an automatic backup is due.
public enum BackupSchedule {
    public static func isDue(last: Date?, now: Date, interval: TimeInterval = BackupFormat.autoInterval) -> Bool {
        guard let last else { return true }
        return now.timeIntervalSince(last) > interval
    }
}

// MARK: - Zip writer

/// Minimal STORE-only zip writer (no compression: the SQLite file is the bulk and the reader handles both methods).
public enum ZipWriter {
    static let table: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1) }
        return c
    }

    public static func crc32(_ data: Data) -> UInt32 {
        var c: UInt32 = 0xFFFFFFFF
        data.withUnsafeBytes { buf in
            for b in buf { c = table[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
        }
        return c ^ 0xFFFFFFFF
    }

    private static func le16(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)] }
    private static func le32(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)] }

    /// Writes the archive to `url` (entry data is loaded one at a time). Entries over 4 GiB are not supported.
    public static func write(_ entries: [(name: String, data: Data)], to url: URL) throws {
        _ = FileManager.default.createFile(atPath: url.path, contents: nil)
        let h = try FileHandle(forWritingTo: url)
        defer { try? h.close() }
        var offset = 0
        var central = Data()
        for (name, data) in entries {
            guard data.count < 0xFFFF_FFFF, offset < 0xFFFF_FFFF else { throw BackupError.writeFailed("file too large") }
            let nameBytes = Array(name.utf8)
            let crc = Int(crc32(data))
            var local = Data()
            local.append(contentsOf: le32(0x04034b50) + le16(20) + le16(0x0800) + le16(0) + le16(0) + le16(0x21))
            local.append(contentsOf: le32(crc) + le32(data.count) + le32(data.count) + le16(nameBytes.count) + le16(0))
            local.append(contentsOf: nameBytes)
            try h.write(contentsOf: local)
            try h.write(contentsOf: data)
            central.append(contentsOf: le32(0x02014b50) + le16(20) + le16(20) + le16(0x0800) + le16(0) + le16(0) + le16(0x21))
            central.append(contentsOf: le32(crc) + le32(data.count) + le32(data.count) + le16(nameBytes.count) + le16(0) + le16(0))
            central.append(contentsOf: le16(0) + le16(0) + le32(0) + le32(offset))
            central.append(contentsOf: nameBytes)
            offset += local.count + data.count
        }
        try h.write(contentsOf: central)
        var end = Data()
        end.append(contentsOf: le32(0x06054b50) + le16(0) + le16(0) + le16(entries.count) + le16(entries.count))
        end.append(contentsOf: le32(central.count) + le32(offset) + le16(0))
        try h.write(contentsOf: end)
        try h.synchronize()
    }
}
