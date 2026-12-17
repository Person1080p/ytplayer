import Foundation
import YTPCore

/// Library <-> Last.fm loves planner (importers.rs `plan_sync`, spec-server 9.6).
public enum LastFmSync {
    public struct LibraryRow: Hashable, Sendable {
        public var id: Int
        public var provider: String
        public var artist: String
        public var title: String
        public init(id: Int, provider: String, artist: String, title: String) { self.id = id; self.provider = provider; self.artist = artist; self.title = title }
    }

    public struct Song: Hashable, Sendable { public var key: String; public var artist: String; public var title: String }

    public struct Plan: Equatable, Sendable {
        public var love: [Song] = []
        public var unlove: [Song] = []
        public var remove: [(key: String, ids: [Int])] = []
        public var add: [Song] = []
        public var both: [String] = []
        public var pending: [String] = []

        public static func == (a: Plan, b: Plan) -> Bool {
            a.love == b.love && a.unlove == b.unlove && a.add == b.add && a.both == b.both && a.pending == b.pending
                && a.remove.map(\.key) == b.remove.map(\.key) && a.remove.map(\.ids) == b.remove.map(\.ids)
        }
    }

    /// Song identity for comparing the library with Last.fm.
    public static func loveKey(_ artist: String, _ title: String) -> String { Matching.nameKey(artist: artist, title: title) }

    public static func plan(library: [LibraryRow], loved: [(artist: String, title: String)], prev: [String: Bool]) -> Plan {
        var libKeys: [String: (ids: [Int], artist: String, title: String)] = [:]
        for r in library {
            let k = loveKey(r.artist, r.title)
            var e = libKeys[k] ?? ([], r.artist, r.title)
            e.ids.append(r.id)
            libKeys[k] = e
        }
        var lfKeys: [String: (artist: String, title: String)] = [:]
        for (a, t) in loved { let k = loveKey(a, t); if lfKeys[k] == nil { lfKeys[k] = (a, t) } }

        var plan = Plan()
        var byTitle: [String: [String]] = [:]
        for k in libKeys.keys.sorted() where lfKeys[k] == nil {
            let title = k.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).dropFirst().first.map(String.init) ?? ""
            byTitle[title, default: []].append(k)
        }
        var pairedLib = Set<String>(), pairedLf = Set<String>()
        for k in lfKeys.keys.sorted() where libKeys[k] == nil {
            let parts = k.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            let artist = parts[0], title = parts.count > 1 ? parts[1] : ""
            if title.isEmpty { continue }
            guard var cands = byTitle[title] else { continue }
            if let pos = cands.firstIndex(where: { c in
                let ca = c.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
                return Matching.similarity(ca, artist) >= 0.5 || (ca.count >= 4 && artist.hasPrefix(String(ca.prefix(4))))
            }) {
                let c = cands.remove(at: pos)
                byTitle[title] = cands
                plan.both += [c, k]
                pairedLib.insert(c); pairedLf.insert(k)
            }
        }
        for k in libKeys.keys.sorted() {
            guard !pairedLib.contains(k), let (ids, a, t) = libKeys[k] else { continue }
            if lfKeys[k] != nil { plan.both.append(k); continue }
            switch prev[k] {
            case true?: plan.remove.append((k, ids))
            case false?: plan.pending.append(k)
            case nil: plan.love.append(Song(key: k, artist: Format.firstArtist(a), title: t))
            }
        }
        for k in lfKeys.keys.sorted() {
            guard !pairedLf.contains(k), libKeys[k] == nil, let (a, t) = lfKeys[k] else { continue }
            if prev[k] != nil { plan.unlove.append(Song(key: k, artist: a, title: t)) } else { plan.add.append(Song(key: k, artist: a, title: t)) }
        }
        plan.love.sort { ($0.key, $0.artist, $0.title) < ($1.key, $1.artist, $1.title) }
        plan.add.sort { ($0.key, $0.artist, $0.title) < ($1.key, $1.artist, $1.title) }
        return plan
    }

    /// Safety abort: too many removals relative to the saved state.
    public static func safetyMessage(_ plan: Plan, prevCount: Int, serviceName: String = "Last.fm") -> String? {
        let removals = plan.remove.count + plan.unlove.count
        guard removals > 25 && removals * 4 > prevCount else { return nil }
        return "stopped: this sync would remove \(plan.remove.count) songs from your library and un-love \(plan.unlove.count) on \(serviceName), which looks wrong. Nothing was changed."
    }

    public static func summary(loved: Int, unloved: Int, removed: Int, added: Int, failed: Int, serviceName: String = "Last.fm") -> String {
        var s = "♥ \(loved) on \(serviceName) · +\(added) to library"
        if unloved > 0 { s += " · un-loved \(unloved)" }
        if removed > 0 { s += " · removed \(removed)" }
        if failed > 0 { s += " · \(failed) failed" }
        return s
    }
}
