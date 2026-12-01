import Foundation

public enum Format {
    /// `m:ss` or `h:mm:ss` (floored, zero-padded); nil / non-finite / negative → `–:––`.
    public static func time(_ seconds: Double?) -> String {
        guard let s = seconds, s.isFinite, s >= 0 else { return "–:––" }
        let total = Int(s.rounded(.down))
        let h = total / 3600, m = (total % 3600) / 60, sec = total % 60
        func pad(_ n: Int) -> String { n < 10 ? "0\(n)" : "\(n)" }
        return h > 0 ? "\(h):\(pad(m)):\(pad(sec))" : "\(m):\(pad(sec))"
    }

    public static func time(_ seconds: Int?) -> String { time(seconds.map(Double.init)) }

    /// "just now", "N min ago", "N h ago", "N days ago" (Spotify detail) / "N d ago" when `shortDays`.
    public static func ago(_ unixSeconds: Int, now: Int, shortDays: Bool = false) -> String {
        let d = max(0, now - unixSeconds)
        if d < 60 { return "just now" }
        if d < 3600 { return "\(d / 60) min ago" }
        if d < 86400 { return "\(d / 3600) h ago" }
        return shortDays ? "\(d / 86400) d ago" : "\(d / 86400) days ago"
    }

    /// Cache size: >= 1 GB as `x.x GB`, else `N MB`.
    public static func bytes(_ n: Int64) -> String {
        let gb = Double(n) / 1_000_000_000
        if gb >= 1 { return String(format: "%.1f GB", gb) }
        return "\(Int((Double(n) / 1_000_000).rounded())) MB"
    }

    /// The text before the first `", "` (artists are stored comma-joined).
    public static func firstArtist(_ artist: String) -> String {
        if let r = artist.range(of: ", ") { return String(artist[..<r.lowerBound]).trimmingCharacters(in: .whitespaces) }
        return artist.trimmingCharacters(in: .whitespaces)
    }
}
