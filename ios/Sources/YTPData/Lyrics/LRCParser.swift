import Foundation

/// Parser for LRC ("[mm:ss.xx]text"): several timestamps per line, `[offset:±ms]`, metadata tags (`[ar:]`, `[length:]`…),
/// enhanced word tags (`<mm:ss.xx>`), blank lines (kept as instrumental gaps) and malformed lines (skipped).
public enum LRCParser {
    public struct Parsed: Sendable, Equatable {
        public var lines: [LyricLine]
        public var length: Double?
    }

    public static func parse(_ text: String) -> Parsed {
        var out: [LyricLine] = []
        var offset = 0.0
        var length: Double?
        // "\r\n" is one Character in Swift: normalise before splitting.
        for raw in text.replacingOccurrences(of: "\r\n", with: "\n").split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            var rest = Substring(raw).drop(while: { $0 == " " || $0 == "\t" || $0 == "\u{FEFF}" })
            var times: [Double] = []
            var isMeta = false
            while rest.first == "[", let close = rest.firstIndex(of: "]") {
                let tag = rest[rest.index(after: rest.startIndex)..<close]
                if let t = timestamp(tag) {
                    times.append(t)
                } else if let colon = tag.firstIndex(of: ":"), times.isEmpty {
                    // Metadata line: [ar:], [ti:], [offset:], [length:]...
                    let key = tag[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                    let value = tag[tag.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    if key == "offset", let ms = Double(value) { offset = ms / 1000 }
                    else if key == "length" { length = timestamp(Substring(value)) }
                    isMeta = true
                    break
                } else { break }
                rest = rest[rest.index(after: close)...]
            }
            if isMeta { continue }
            guard !times.isEmpty else { continue }
            let text = stripWordTags(String(rest)).trimmingCharacters(in: .whitespaces)
            for t in times { out.append(LyricLine(time: t, text: text)) }
        }
        // LRC offset: positive = lyrics appear sooner (the tag shifts them earlier).
        let shifted = out.map { LyricLine(time: max(0, $0.time - offset), text: $0.text) }
        var sorted = shifted.enumerated().sorted { ($0.element.time, $0.offset) < ($1.element.time, $1.offset) }.map(\.element)
        // A leading run of blanks before the first lyric adds nothing; trailing blanks stay (they end the last line).
        while let f = sorted.first, f.text.isEmpty, sorted.count > 1 { sorted.removeFirst() }
        return Parsed(lines: sorted, length: length)
    }

    /// "mm:ss", "mm:ss.xx", "h:mm:ss.xx" -> seconds. nil when the tag is not a timestamp.
    static func timestamp(_ tag: Substring) -> Double? {
        let parts = tag.split(separator: ":", omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count) else { return nil }
        let secSplit = parts[parts.count - 1].split(separator: ".", omittingEmptySubsequences: false)
        guard (1...2).contains(secSplit.count), !secSplit[0].isEmpty, secSplit[0].allSatisfy({ $0.isASCII && $0.isNumber }),
              let seconds = Double(secSplit[0]) else { return nil }
        var fraction = 0.0
        if secSplit.count == 2 {
            guard secSplit[1].allSatisfy({ $0.isASCII && $0.isNumber }), let f = Double("0." + secSplit[1]) else { return nil }
            fraction = f
        }
        var total = 0.0
        for p in parts.dropLast() {
            guard !p.isEmpty, p.allSatisfy({ $0.isASCII && $0.isNumber }), let v = Double(p) else { return nil }
            total = total * 60 + v
        }
        return total * 60 + seconds + fraction
    }

    private static func stripWordTags(_ s: String) -> String {
        guard s.contains("<") else { return s }
        return s.replacingOccurrences(of: "<\\d{1,2}:\\d{2}(?:[.:]\\d+)?>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "  +", with: " ", options: .regularExpression)
    }
}
