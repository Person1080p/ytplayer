import Foundation
import YTPCore

/// Pure-Swift RFC 1951 inflate (+ gzip wrapper), after zlib's `puff`. No zlib/Compression dependency, so it behaves
/// identically on Linux and iOS.
public enum Inflate {
    struct Huffman {
        var count = [Int](repeating: 0, count: 16)
        var symbol: [Int]
        init(lengths: [Int]) {
            symbol = [Int](repeating: 0, count: lengths.count)
            for l in lengths { count[l] += 1 }
            var offs = [Int](repeating: 0, count: 16)
            for i in 1..<15 { offs[i + 1] = offs[i] + count[i] }
            for (sym, l) in lengths.enumerated() where l != 0 { symbol[offs[l]] = sym; offs[l] += 1 }
        }
    }

    struct Reader {
        let data: [UInt8]
        var pos: Int
        var bitBuf = 0
        var bitCnt = 0
        init(_ d: [UInt8], start: Int = 0) { data = d; pos = start }

        mutating func bits(_ need: Int) throws -> Int {
            var val = bitBuf
            while bitCnt < need {
                guard pos < data.count else { throw YTPError.badRequest("Corrupt compressed data") }
                val |= Int(data[pos]) << bitCnt
                pos += 1
                bitCnt += 8
            }
            bitBuf = val >> need
            bitCnt -= need
            return val & ((1 << need) - 1)
        }

        mutating func decode(_ h: Huffman) throws -> Int {
            var code = 0, first = 0, index = 0
            for len in 1...15 {
                code |= try bits(1)
                let count = h.count[len]
                if code - count < first { return h.symbol[index + (code - first)] }
                index += count
                first += count
                first <<= 1
                code <<= 1
            }
            throw YTPError.badRequest("Corrupt compressed data")
        }
    }

    static let lbase = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258]
    static let lext = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0]
    static let dbase = [1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577]
    static let dext = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13]

    static let fixedLit: Huffman = {
        var l = [Int](repeating: 8, count: 288)
        for i in 144..<256 { l[i] = 9 }
        for i in 256..<280 { l[i] = 7 }
        return Huffman(lengths: l)
    }()
    static let fixedDist = Huffman(lengths: [Int](repeating: 5, count: 30))

    /// Raw deflate stream starting at `start`. `maxOutput` caps the result (zip-bomb guard).
    public static func inflate(_ data: [UInt8], start: Int = 0, maxOutput: Int = 256 * 1024 * 1024) throws -> [UInt8] {
        var r = Reader(data, start: start)
        var out: [UInt8] = []
        func codes(_ lit: Huffman, _ dist: Huffman) throws {
            while true {
                var sym = try r.decode(lit)
                if sym < 256 {
                    out.append(UInt8(sym))
                } else if sym == 256 {
                    return
                } else {
                    sym -= 257
                    guard sym < 29 else { throw YTPError.badRequest("Corrupt compressed data") }
                    let len = lbase[sym] + (try r.bits(lext[sym]))
                    let ds = try r.decode(dist)
                    guard ds < 30 else { throw YTPError.badRequest("Corrupt compressed data") }
                    let d = dbase[ds] + (try r.bits(dext[ds]))
                    guard d <= out.count else { throw YTPError.badRequest("Corrupt compressed data") }
                    let from = out.count - d
                    for i in 0..<len { out.append(out[from + i]) }
                }
                if out.count > maxOutput { throw YTPError.badRequest("Compressed file is too large") }
            }
        }
        var last = 0
        repeat {
            last = try r.bits(1)
            switch try r.bits(2) {
            case 0:
                r.bitBuf = 0; r.bitCnt = 0
                guard r.pos + 4 <= data.count else { throw YTPError.badRequest("Corrupt compressed data") }
                let len = Int(data[r.pos]) | Int(data[r.pos + 1]) << 8
                r.pos += 4
                guard r.pos + len <= data.count else { throw YTPError.badRequest("Corrupt compressed data") }
                out.append(contentsOf: data[r.pos..<(r.pos + len)])
                r.pos += len
            case 1:
                try codes(fixedLit, fixedDist)
            case 2:
                let nlen = try r.bits(5) + 257, ndist = try r.bits(5) + 1, ncode = try r.bits(4) + 4
                guard nlen <= 286, ndist <= 30 else { throw YTPError.badRequest("Corrupt compressed data") }
                let order = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15]
                var lengths = [Int](repeating: 0, count: 19)
                for i in 0..<ncode { lengths[order[i]] = try r.bits(3) }
                let lencode = Huffman(lengths: lengths)
                var ls = [Int](repeating: 0, count: nlen + ndist)
                var idx = 0
                while idx < nlen + ndist {
                    var sym = try r.decode(lencode)
                    if sym < 16 { ls[idx] = sym; idx += 1 } else {
                        var len = 0, rep = 0
                        if sym == 16 {
                            guard idx > 0 else { throw YTPError.badRequest("Corrupt compressed data") }
                            len = ls[idx - 1]; rep = 3 + (try r.bits(2))
                        } else if sym == 17 { rep = 3 + (try r.bits(3)) } else { rep = 11 + (try r.bits(7)) }
                        sym = 0
                        guard idx + rep <= nlen + ndist else { throw YTPError.badRequest("Corrupt compressed data") }
                        for _ in 0..<rep { ls[idx] = len; idx += 1 }
                    }
                }
                try codes(Huffman(lengths: Array(ls[0..<nlen])), Huffman(lengths: Array(ls[nlen...])))
            default:
                throw YTPError.badRequest("Corrupt compressed data")
            }
        } while last == 0
        return out
    }

    /// gzip member: header skipped, deflate body inflated (CRC not verified).
    public static func gunzip(_ data: [UInt8], maxOutput: Int = 256 * 1024 * 1024) throws -> [UInt8] {
        guard data.count > 18, data[0] == 0x1f, data[1] == 0x8b, data[2] == 8 else { throw YTPError.badRequest("Not a gzip file") }
        let flags = data[3]
        var p = 10
        if flags & 4 != 0 { guard p + 2 <= data.count else { throw YTPError.badRequest("Corrupt gzip header") }; p += 2 + (Int(data[p]) | Int(data[p + 1]) << 8) }
        if flags & 8 != 0 { while p < data.count && data[p] != 0 { p += 1 }; p += 1 }
        if flags & 16 != 0 { while p < data.count && data[p] != 0 { p += 1 }; p += 1 }
        if flags & 2 != 0 { p += 2 }
        guard p < data.count else { throw YTPError.badRequest("Corrupt gzip header") }
        return try inflate(data, start: p, maxOutput: maxOutput)
    }
}
