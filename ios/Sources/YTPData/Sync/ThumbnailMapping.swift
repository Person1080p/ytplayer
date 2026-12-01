import Foundation
import YTPCore

/// Thumbnails on the wire are the server's native format (`/api/plex/art?path=…`, `/api/jellyfin/art?id=…`);
/// on the phone they're pseudo URLs (`ytp-plex://…`, `ytp-jf://…`). docs/SYNC.md §9.4.
public enum ThumbnailMapping {
    static let plexWire = "/api/plex/art?path="
    static let jfWire = "/api/jellyfin/art?id="

    private static let pathAllowed: CharacterSet = {
        var s = CharacterSet.urlQueryAllowed
        s.remove(charactersIn: "&=+/?")
        return s
    }()

    /// Wire → iOS.
    public static func toLocal(_ t: String?) -> String? {
        guard let t else { return nil }
        if let r = t.range(of: plexWire) {
            let p = String(t[r.upperBound...])
            return "ytp-plex://" + (p.removingPercentEncoding ?? p)
        }
        if let r = t.range(of: jfWire) { return "ytp-jf://" + String(t[r.upperBound...]) }
        return t
    }

    /// iOS → wire. Folder art is device-local, so it becomes nil.
    public static func toWire(_ t: String?) -> String? {
        guard let t else { return nil }
        if t.hasPrefix("ytp-plex://") {
            let p = String(t.dropFirst("ytp-plex://".count))
            return plexWire + (p.addingPercentEncoding(withAllowedCharacters: pathAllowed) ?? p)
        }
        if t.hasPrefix("ytp-jf://") { return jfWire + String(t.dropFirst("ytp-jf://".count)) }
        if t.hasPrefix("ytp-folder://") { return nil }
        return t
    }

    static func local(_ t: Track?) -> Track? { t.map { var x = $0; x.thumbnail = toLocal(x.thumbnail); return x } }
    static func wire(_ t: Track?) -> Track? { t.map { var x = $0; x.thumbnail = toWire(x.thumbnail); return x } }
}
