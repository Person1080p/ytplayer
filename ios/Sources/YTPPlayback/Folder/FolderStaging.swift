import Foundation
import YTPCore

/// Copies of upcoming music-folder songs in the app's own storage.
///
/// A picked folder lives outside the app (On My iPhone, iCloud Drive, a third-party File Provider). Its files can be
/// unreadable while the phone is locked (a data-protection class that locks with the device) or need the provider's
/// extension, which may not run in the background. When the next song is prepared (ahead of the boundary, usually
/// while the phone is still unlocked) the engine copies it here; the app's files are readable while locked
/// (`completeUntilFirstUserAuthentication`), so the boundary never depends on the provider. Only the newest `keep`
/// copies are kept.
public enum FolderStaging {
    public static let keep = 4

    /// Whether `url` lies inside `container` (the app's own files need no copy).
    public static func isInside(_ url: URL, container: URL) -> Bool {
        let a = url.standardizedFileURL.resolvingSymlinksInPath().path
        let b = container.standardizedFileURL.resolvingSymlinksInPath().path
        return a == b || a.hasPrefix(b.hasSuffix("/") ? b : b + "/")
    }

    /// The staged copy of `source` in `directory` (made now, or reused when it is as big as and newer than the source).
    /// Throws a readable `YTPError.unavailable` when the source can't be read (locked by data protection, evicted).
    public static func stage(_ source: URL, in directory: URL, keep: Int = keep) throws -> URL {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let ext = source.pathExtension.isEmpty ? "audio" : source.pathExtension
        let name = String(Digest.fnv1a64(source.standardizedFileURL.path), radix: 16) + "." + ext
        let dest = directory.appendingPathComponent(name)
        let srcAttrs = try? fm.attributesOfItem(atPath: source.path)
        if let d = try? fm.attributesOfItem(atPath: dest.path), let size = d[.size] as? Int64, size > 0,
           size == (srcAttrs?[.size] as? Int64),
           let made = d[.modificationDate] as? Date, made >= (srcAttrs?[.modificationDate] as? Date ?? .distantFuture) {
            try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: dest.path)
            return dest
        }
        let partial = directory.appendingPathComponent(name + ".part")
        try? fm.removeItem(at: partial)
        do {
            // Read through a handle (not `copyItem`): the error says exactly why a locked or evicted file can't be read.
            let input = try FileHandle(forReadingFrom: source)
            defer { try? input.close() }
            guard fm.createFile(atPath: partial.path, contents: nil, attributes: protectedAttributes) else {
                throw YTPError.unavailable("Couldn't make room for the music folder copy")
            }
            let output = try FileHandle(forWritingTo: partial)
            defer { try? output.close() }
            while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
                try output.write(contentsOf: chunk)
            }
        } catch {
            try? fm.removeItem(at: partial)
            if let e = error as? YTPError { throw e }
            let ns = error as NSError
            throw YTPError.unavailable("The music folder file can't be read now (\(ns.domain) \(ns.code))")
        }
        try? fm.removeItem(at: dest)
        try fm.moveItem(at: partial, to: dest)
        prune(directory, keep: keep, except: dest)
        return dest
    }

    static var protectedAttributes: [FileAttributeKey: Any] {
        #if os(iOS)
        return [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        #else
        return [:]
        #endif
    }

    /// Keeps the `keep` most recently used copies (an item still playing a removed copy keeps reading it).
    static func prune(_ directory: URL, keep: Int, except: URL) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return }
        let files: [(URL, Date)] = names.filter { !$0.hasSuffix(".part") }.compactMap { n in
            let u = directory.appendingPathComponent(n)
            let d = (try? fm.attributesOfItem(atPath: u.path))?[.modificationDate] as? Date ?? .distantPast
            return (u, d)
        }
        guard files.count > keep else { return }
        for (u, _) in files.sorted(by: { $0.1 > $1.1 }).dropFirst(keep) where u.lastPathComponent != except.lastPathComponent {
            try? fm.removeItem(at: u)
        }
    }
}
