import Foundation
import YTPCore

/// Binary and XML property lists to `JSONValue`, keeping NSKeyedArchiver UIDs (`{"$uid": n}`), which
/// `PropertyListSerialization` loses (spec-server 7.4).
public enum PlistReader {
    public static func isBinary(_ d: [UInt8]) -> Bool { d.count > 8 && d.starts(with: Array("bplist".utf8)) }

    /// Binary or XML plist -> JSON tree (data blobs: nested bplist is decoded and unarchived, JSON data is parsed).
    public static func toJSON(_ data: [UInt8]) throws -> JSONValue {
        if isBinary(data) { return try BinaryParser(data).parse() }
        var p = XMLParser2(String(decoding: data, as: UTF8.self))
        return try p.parse()
    }

    static func dataValue(_ bytes: [UInt8]) -> JSONValue {
        if isBinary(bytes), let v = try? BinaryParser(bytes).parse() { return KeyedUnarchiver.unarchive(v) }
        if let v = try? JSONValue.parse(Data(bytes)) { return v }
        return .null
    }

    static func dateString(_ secondsSince2001: Double) -> String {
        let f = ISO8601DateFormatter()
        return f.string(from: Date(timeIntervalSinceReferenceDate: secondsSince2001))
    }

    struct BinaryParser {
        let d: [UInt8]
        var offsetSize = 0, refSize = 0, numObjects = 0, top = 0, tableOffset = 0
        init(_ d: [UInt8]) throws {
            self.d = d
            guard d.count >= 40 else { throw YTPError.badRequest("reading plist") }
            let t = d.count - 32
            offsetSize = Int(d[t + 6]); refSize = Int(d[t + 7])
            numObjects = BinaryParser.be(d, t + 8, 8); top = BinaryParser.be(d, t + 16, 8); tableOffset = BinaryParser.be(d, t + 24, 8)
            guard (1...8).contains(offsetSize), (1...8).contains(refSize), tableOffset >= 8, tableOffset + numObjects * offsetSize <= t else {
                throw YTPError.badRequest("reading plist")
            }
        }
        static func be(_ d: [UInt8], _ o: Int, _ n: Int) -> Int {
            var v = 0
            for i in 0..<n where o + i < d.count { v = (v << 8) | Int(d[o + i]) }
            return v
        }
        func parse() throws -> JSONValue { try object(top, depth: 0) }

        func object(_ index: Int, depth: Int) throws -> JSONValue {
            guard index < numObjects, depth < 200 else { throw YTPError.badRequest("reading plist") }
            let off = BinaryParser.be(d, tableOffset + index * offsetSize, offsetSize)
            guard off < d.count else { throw YTPError.badRequest("reading plist") }
            let marker = d[off]
            let type = marker >> 4, low = Int(marker & 0xF)
            func length(_ o: inout Int) throws -> Int {
                if low != 0xF { return low }
                guard o < d.count, d[o] >> 4 == 1 else { throw YTPError.badRequest("reading plist") }
                let n = 1 << Int(d[o] & 0xF)
                let v = BinaryParser.be(d, o + 1, n)
                o += 1 + n
                return v
            }
            var o = off + 1
            switch type {
            case 0x0:
                switch low { case 0x8: return .bool(false); case 0x9: return .bool(true); default: return .null }
            case 0x1:
                let n = 1 << low
                guard o + n <= d.count else { throw YTPError.badRequest("reading plist") }
                if n == 8 { return .number(Double(Int64(bitPattern: UInt64(BinaryParser.be(d, o, 8))))) }
                return .number(Double(BinaryParser.be(d, o, n)))
            case 0x2:
                let n = 1 << low
                guard o + n <= d.count else { throw YTPError.badRequest("reading plist") }
                if n == 4 { return .number(Double(Float(bitPattern: UInt32(BinaryParser.be(d, o, 4))))) }
                return .number(Double(bitPattern: UInt64(BinaryParser.be(d, o, 8))))
            case 0x3:
                guard o + 8 <= d.count else { throw YTPError.badRequest("reading plist") }
                return .string(PlistReader.dateString(Double(bitPattern: UInt64(BinaryParser.be(d, o, 8)))))
            case 0x4:
                let n = try length(&o)
                guard o + n <= d.count else { throw YTPError.badRequest("reading plist") }
                return PlistReader.dataValue(Array(d[o..<(o + n)]))
            case 0x5:
                let n = try length(&o)
                guard o + n <= d.count else { throw YTPError.badRequest("reading plist") }
                return .string(String(decoding: d[o..<(o + n)], as: UTF8.self))
            case 0x6:
                let n = try length(&o)
                guard o + n * 2 <= d.count else { throw YTPError.badRequest("reading plist") }
                var units: [UInt16] = []
                for i in 0..<n { units.append(UInt16(d[o + 2 * i]) << 8 | UInt16(d[o + 2 * i + 1])) }
                return .string(String(decoding: units, as: UTF16.self))
            case 0x8:
                let n = low + 1
                guard o + n <= d.count else { throw YTPError.badRequest("reading plist") }
                return .object(["$uid": .number(Double(BinaryParser.be(d, o, n)))])
            case 0xA, 0xC:
                let n = try length(&o)
                guard o + n * refSize <= d.count else { throw YTPError.badRequest("reading plist") }
                return .array(try (0..<n).map { try object(BinaryParser.be(d, o + $0 * refSize, refSize), depth: depth + 1) })
            case 0xD:
                let n = try length(&o)
                guard o + 2 * n * refSize <= d.count else { throw YTPError.badRequest("reading plist") }
                var dict: [String: JSONValue] = [:]
                for i in 0..<n {
                    let k = try object(BinaryParser.be(d, o + i * refSize, refSize), depth: depth + 1)
                    let v = try object(BinaryParser.be(d, o + (n + i) * refSize, refSize), depth: depth + 1)
                    if let ks = k.stringValue { dict[ks] = v }
                }
                return .object(dict)
            default:
                return .null
            }
        }
    }

    /// Small tolerant XML plist reader (no XMLParser dependency, which is a separate module on Linux).
    struct XMLParser2 {
        let s: [Character]
        var pos = 0
        init(_ text: String) { s = Array(text) }

        enum Tok { case open(String), close(String), selfClosing(String), text(String), end }

        mutating func next() -> Tok {
            while pos < s.count {
                if s[pos] == "<" {
                    if pos + 3 < s.count, s[pos + 1] == "!", s[pos + 2] == "-", s[pos + 3] == "-" {
                        while pos + 2 < s.count, !(s[pos] == "-" && s[pos + 1] == "-" && s[pos + 2] == ">") { pos += 1 }
                        pos += 3
                        continue
                    }
                    if pos + 1 < s.count, s[pos + 1] == "?" || s[pos + 1] == "!" {
                        var depth = 0
                        while pos < s.count {
                            if s[pos] == "<" { depth += 1 } else if s[pos] == ">" { depth -= 1; if depth <= 0 { pos += 1; break } }
                            pos += 1
                        }
                        continue
                    }
                    var j = pos + 1
                    while j < s.count, s[j] != ">" { j += 1 }
                    let body = String(s[(pos + 1)..<min(j, s.count)])
                    pos = j + 1
                    if body.hasPrefix("/") { return .close(String(body.dropFirst()).trimmingCharacters(in: .whitespaces)) }
                    let name = String(body.prefix { !$0.isWhitespace && $0 != "/" })
                    return body.hasSuffix("/") ? .selfClosing(name) : .open(name)
                }
                var j = pos
                while j < s.count, s[j] != "<" { j += 1 }
                let t = String(s[pos..<j])
                pos = j
                if t.allSatisfy({ $0.isWhitespace }) { continue }
                return .text(t)
            }
            return .end
        }

        static func unescape(_ t: String) -> String {
            guard t.contains("&") else { return t }
            var r = t.replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
                .replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&apos;", with: "'")
            if let re = try? NSRegularExpression(pattern: "&#(x?[0-9A-Fa-f]+);") {
                let ns = r as NSString
                for m in re.matches(in: r, range: NSRange(location: 0, length: ns.length)).reversed() {
                    let code = ns.substring(with: m.range(at: 1))
                    let n = code.hasPrefix("x") ? Int(code.dropFirst(), radix: 16) : Int(code)
                    if let n, let u = Unicode.Scalar(n) { r = (r as NSString).replacingCharacters(in: m.range, with: String(Character(u))) }
                }
            }
            return r.replacingOccurrences(of: "&amp;", with: "&")
        }

        mutating func parse() throws -> JSONValue {
            while true {
                switch next() {
                case .open(let n) where n == "plist": continue
                case .open(let n): return try value(n, depth: 0)
                case .selfClosing(let n): return try value(n, depth: 0, selfClosing: true)
                case .end: throw YTPError.badRequest("reading plist")
                default: continue
                }
            }
        }

        mutating func textContent(_ name: String) -> String {
            var t = ""
            while true {
                switch next() {
                case .text(let x): t += x
                case .close(let n) where n == name: return XMLParser2.unescape(t)
                case .end: return XMLParser2.unescape(t)
                default: continue
                }
            }
        }

        mutating func value(_ name: String, depth: Int, selfClosing: Bool = false) throws -> JSONValue {
            guard depth < 200 else { throw YTPError.badRequest("reading plist") }
            switch name {
            case "true": if !selfClosing { _ = textContent(name) }; return .bool(true)
            case "false": if !selfClosing { _ = textContent(name) }; return .bool(false)
            case "string": return selfClosing ? .string("") : .string(textContent(name))
            case "key": return selfClosing ? .string("") : .string(textContent(name))
            case "integer", "real": return .number(Double(textContent(name).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0)
            case "date": return .string(textContent(name))
            case "data":
                let b64 = textContent(name)
                guard let d = Data(base64Encoded: b64, options: .ignoreUnknownCharacters) else { return .null }
                return PlistReader.dataValue(Array(d))
            case "array":
                if selfClosing { return .array([]) }
                var items: [JSONValue] = []
                while true {
                    switch next() {
                    case .open(let n): items.append(try value(n, depth: depth + 1))
                    case .selfClosing(let n): items.append(try value(n, depth: depth + 1, selfClosing: true))
                    case .close, .end: return .array(items)
                    case .text: continue
                    }
                }
            case "dict":
                if selfClosing { return .object([:]) }
                var dict: [String: JSONValue] = [:]
                var key: String?
                loop: while true {
                    switch next() {
                    case .open(let n):
                        if n == "key" { key = textContent("key"); continue }
                        let v = try value(n, depth: depth + 1)
                        if let k = key { dict[k] = v; key = nil }
                    case .selfClosing(let n):
                        let v = try value(n, depth: depth + 1, selfClosing: true)
                        if let k = key { dict[k] = v; key = nil }
                    case .close, .end: break loop
                    case .text: continue
                    }
                }
                if dict.count == 1, let uid = dict["CF$UID"], let n = uid.doubleValue { return .object(["$uid": .number(n)]) }
                return .object(dict)
            default:
                if !selfClosing { _ = textContent(name) }
                return .null
            }
        }
    }
}
