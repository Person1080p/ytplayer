import Foundation
import YTPCore

/// Resolves an NSKeyedArchiver object graph (with `{"$uid": n}` references) into plain JSON; other values pass through
/// (spec-server 7.4).
public enum KeyedUnarchiver {
    static let maxDepth = 64

    public static func unarchive(_ v: JSONValue) -> JSONValue {
        guard let objects = v["$objects"]?.arrayValue, v["$archiver"]?.stringValue == "NSKeyedArchiver" else { return v }
        var root: JSONValue?
        if let top = v["$top"] {
            root = top["root"] ?? top.sortedEntries.first?.value
        }
        guard let root else { return v }
        return resolve(root, objects, 0)
    }

    static func resolve(_ v: JSONValue, _ objects: [JSONValue], _ depth: Int) -> JSONValue {
        if depth > maxDepth { return .null }
        if let uid = v["$uid"]?.intValue, v.objectValue != nil {
            guard uid >= 0, uid < objects.count else { return .null }
            if objects[uid].stringValue == "$null" { return .null }
            return resolve(objects[uid], objects, depth + 1)
        }
        switch v {
        case .object(let m):
            if let keys = m["NS.keys"]?.arrayValue, let vals = m["NS.objects"]?.arrayValue {
                var out: [String: JSONValue] = [:]
                for (k, val) in zip(keys, vals) {
                    if case .string(let ks) = resolve(k, objects, depth + 1) { out[ks] = resolve(val, objects, depth + 1) }
                }
                return .object(out)
            }
            if let vals = m["NS.objects"]?.arrayValue { return .array(vals.map { resolve($0, objects, depth + 1) }) }
            if let s = m["NS.string"] ?? m["NS.relative"] { return resolve(s, objects, depth + 1) }
            if let t = m["NS.time"] { return t }
            var out: [String: JSONValue] = [:]
            for (k, x) in m where k != "$class" { out[k] = resolve(x, objects, depth + 1) }
            return .object(out)
        case .array(let a):
            return .array(a.map { resolve($0, objects, depth + 1) })
        default:
            return v
        }
    }
}
