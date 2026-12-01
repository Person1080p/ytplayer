import Foundation
import YTPCore

/// Generic InnerTube JSON helpers (spec-server 2.8). Object keys are walked in byte-wise sorted order, matching
/// the Rust server's `serde_json::Map` (a BTreeMap), so "first match" means the same node on both.
public enum JSONWalk {
    /// Every value of property `key`, depth first. A matched subtree is not searched again for the same key.
    public static func findAll(_ v: JSONValue, _ key: String) -> [JSONValue] {
        var out: [JSONValue] = []
        findAll(v, key, into: &out)
        return out
    }

    static func findAll(_ v: JSONValue, _ key: String, into out: inout [JSONValue]) {
        switch v {
        case .object:
            for (k, child) in v.sortedEntries {
                if k == key { out.append(child) } else { findAll(child, key, into: &out) }
            }
        case .array(let a):
            for c in a { findAll(c, key, into: &out) }
        default:
            break
        }
    }

    /// The first value of property `key`: an object's own `key` first, then its children in sorted-key order.
    public static func firstDeep(_ v: JSONValue?, _ key: String) -> JSONValue? {
        guard let v else { return nil }
        switch v {
        case .object(let o):
            if let direct = o[key] { return direct }
            for (_, child) in v.sortedEntries {
                if let found = firstDeep(child, key) { return found }
            }
            return nil
        case .array(let a):
            for c in a {
                if let found = firstDeep(c, key) { return found }
            }
            return nil
        default:
            return nil
        }
    }

    /// `simpleText`, else the concatenated `runs[*].text`, else "".
    public static func text(_ v: JSONValue?) -> String {
        guard let v else { return "" }
        if let s = v["simpleText"]?.stringValue { return s }
        guard let runs = v["runs"]?.arrayValue else { return "" }
        return runs.compactMap { $0["text"]?.stringValue }.joined()
    }

    /// The last thumbnail URL of the first non-empty `thumbnails` array, upscaled.
    public static func lastThumbnail(_ v: JSONValue?) -> String? {
        guard let v else { return nil }
        for t in findAll(v, "thumbnails") {
            if let url = t.arrayValue?.last?["url"]?.stringValue { return upscaleThumb(url) }
        }
        return nil
    }

    /// googleusercontent / ggpht thumbnails take a size suffix: ask for 544 px cover art.
    public static func upscaleThumb(_ url: String) -> String {
        guard url.contains("googleusercontent.com") || url.contains("ggpht.com"),
              let r = url.range(of: "=w", options: .backwards) else { return url }
        return String(url[..<r.lowerBound]) + "=w544-h544-l90-rj"
    }

    /// `navigationEndpoint.browseEndpoint…pageType` of a run (or of anything holding a `navigationEndpoint`).
    public static func pageType(_ run: JSONValue?) -> String? {
        navPageType(run?["navigationEndpoint"])
    }

    /// `browseEndpoint…pageType` of a navigation endpoint.
    public static func navPageType(_ nav: JSONValue?) -> String? {
        nav?.at("browseEndpoint", "browseEndpointContextSupportedConfigs", "browseEndpointContextMusicConfig", "pageType")?.stringValue
    }

    /// `"3:45"` → 225, `"1:02:03"` → 3723. Non-empty, digits and `:` only; otherwise nil.
    public static func parseDuration(_ s: String) -> Int? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t.allSatisfy({ ($0.isASCII && $0.isNumber) || $0 == ":" }) else { return nil }
        var total = 0
        for part in t.split(separator: ":", omittingEmptySubsequences: false) {
            guard let n = Int(part) else { return nil }
            let (m, o1) = total.multipliedReportingOverflow(by: 60)
            let (a, o2) = m.addingReportingOverflow(n)
            guard !o1, !o2, a <= Int(UInt32.max) else { return nil }
            total = a
        }
        return total
    }

    /// Keeps the first occurrence per videoId.
    public static func dedupe(_ tracks: [Track]) -> [Track] {
        var seen = Set<String>()
        return tracks.filter { seen.insert($0.videoId).inserted }
    }
}
