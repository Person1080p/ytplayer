import Foundation
import YTPCore

/// Minimal zip reader (central directory; stored and deflate entries).
public enum Zip {
    public struct Entry: Sendable {
        public var name: String
        public var data: [UInt8]
    }

    static func u16(_ d: [UInt8], _ o: Int) -> Int { Int(d[o]) | Int(d[o + 1]) << 8 }
    static func u32(_ d: [UInt8], _ o: Int) -> Int { u16(d, o) | u16(d, o + 2) << 16 }

    /// Files (not directories), each capped at `maxEntry` bytes; entries that fail to unpack are skipped.
    public static func entries(_ data: [UInt8], maxEntry: Int = 256 * 1024 * 1024) throws -> [Entry] {
        guard data.count >= 22 else { throw YTPError.badRequest("reading zip") }
        var eocd = -1
        var i = data.count - 22
        let lower = max(0, data.count - 22 - 65535)
        while i >= lower {
            if data[i] == 0x50, data[i + 1] == 0x4b, data[i + 2] == 5, data[i + 3] == 6 { eocd = i; break }
            i -= 1
        }
        guard eocd >= 0 else { throw YTPError.badRequest("reading zip") }
        let count = u16(data, eocd + 10)
        var p = u32(data, eocd + 16)
        var out: [Entry] = []
        for _ in 0..<count {
            guard p + 46 <= data.count, u32(data, p) == 0x02014b50 else { break }
            let method = u16(data, p + 10)
            let csize = u32(data, p + 20)
            let nlen = u16(data, p + 28), elen = u16(data, p + 30), clen = u16(data, p + 32)
            let local = u32(data, p + 42)
            guard p + 46 + nlen <= data.count else { break }
            let name = String(decoding: data[(p + 46)..<(p + 46 + nlen)], as: UTF8.self)
            p += 46 + nlen + elen + clen
            if name.hasSuffix("/") { continue }
            guard local + 30 <= data.count, u32(data, local) == 0x04034b50 else { continue }
            let start = local + 30 + u16(data, local + 26) + u16(data, local + 28)
            guard start <= data.count, start + csize <= data.count else { continue }
            switch method {
            case 0: out.append(Entry(name: name, data: Array(data[start..<(start + csize)])))
            case 8:
                if let d = try? Inflate.inflate(Array(data[start..<(start + csize)]), maxOutput: maxEntry) { out.append(Entry(name: name, data: d)) }
            default: continue
            }
        }
        return out
    }
}
