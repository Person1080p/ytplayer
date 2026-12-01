import Foundation

/// RFC 4180 reader with flexible record length (the `csv` crate defaults: blank lines skipped, quotes doubled).
public enum CSV {
    public static func parse(_ text: String) -> [[String]] {
        var records: [[String]] = []
        var record: [String] = []
        var field = ""
        var inQuotes = false
        var quoted = false
        let chars = Array(text.unicodeScalars)
        var i = 0
        func endRecord() {
            if record.isEmpty && field.isEmpty && !quoted { return }
            record.append(field)
            records.append(record)
            record = []; field = ""; quoted = false
        }
        while i < chars.count {
            let c = chars[i]
            if inQuotes {
                if c == "\"" {
                    if i + 1 < chars.count && chars[i + 1] == "\"" { field.unicodeScalars.append("\""); i += 1 } else { inQuotes = false }
                } else { field.unicodeScalars.append(c) }
            } else if c == "\"" && field.isEmpty && !quoted {
                inQuotes = true; quoted = true
            } else if c == "," {
                record.append(field); field = ""; quoted = false
            } else if c == "\r" {
                if i + 1 < chars.count && chars[i + 1] == "\n" { i += 1 }
                endRecord()
            } else if c == "\n" {
                endRecord()
            } else {
                field.unicodeScalars.append(c)
            }
            i += 1
        }
        endRecord()
        return records
    }

    /// `parse_duration`: digits and colons only ("3:45", "248").
    public static func parseDuration(_ s: String) -> Int? {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty, t.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ":") }) else { return nil }
        var total = 0
        for part in t.split(separator: ":", omittingEmptySubsequences: false) {
            guard let n = Int(part) else { return nil }
            total = total * 60 + n
        }
        return total
    }
}
