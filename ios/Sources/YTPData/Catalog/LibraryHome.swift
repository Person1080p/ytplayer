import Foundation
import YTPCore

extension Array where Element == Shelf {
    /// Drops untitled items and any shelf left with no items, so no screen ever draws an empty shelf.
    var nonEmptyShelves: [Shelf] {
        compactMap { shelf in
            let items = shelf.items.filter { !$0.title.trimmingCharacters(in: .whitespaces).isEmpty }
            return items.isEmpty ? nil : Shelf(title: shelf.title, items: items, rows: shelf.rows)
        }
    }
}

extension MusicCatalog {
    private static let trackColumns = "t.video_id, t.title, t.artist, t.album, t.duration, t.thumbnail"

    /// The first listed artist as written ("A, B & C" -> "A").
    static func firstListedArtist(_ s: String) -> String {
        var first = s.split(separator: ",", omittingEmptySubsequences: false).first.map(String.init) ?? s
        first = first.split(separator: ";", omittingEmptySubsequences: false).first.map(String.init) ?? first
        first = first.split(separator: "/", omittingEmptySubsequences: false).first.map(String.init) ?? first
        if let r = first.range(of: " & ") { first = String(first[..<r.lowerBound]) }
        return first.trimmingCharacters(in: .whitespaces)
    }

    /// The home screen with YouTube off (spec-server 6.6): what you played, your library, more by the artist you played
    /// last, and random songs from each library. Only non-empty shelves.
    func libraryHome() async throws -> [Shelf] {
        let profile = history.activeProfile.rawValue
        let recent = try db.query("""
            SELECT \(Self.trackColumns) FROM history h JOIN tracks t ON t.video_id = h.video_id
            WHERE h.profile = ?1 GROUP BY h.video_id ORDER BY MAX(h.played_at) DESC LIMIT 20
            """, [profile]).compactMap { TrackRepository.track(from: $0) }
        let liked = try db.query("""
            SELECT \(Self.trackColumns) FROM liked l JOIN tracks t ON t.video_id = l.video_id
            GROUP BY t.video_id ORDER BY MAX(l.added_at) DESC LIMIT 20
            """).compactMap { TrackRepository.track(from: $0) }

        var shelves: [Shelf] = []
        func shelf(_ title: String, _ list: [Track]) {
            if !list.isEmpty { shelves.append(Shelf(title: title, items: list.map(HomeItem.song))) }
        }
        let lastArtist = recent.first?.artist
        shelf("Recently played", recent)
        shelf("Your library", liked)
        if let artist = lastArtist, !artist.isEmpty {
            let more = await recommender.libraryByArtist(Track(videoId: "", title: "", artist: artist))
            shelf("More by \(Self.firstListedArtist(artist))", Array(more.prefix(20)))
        }
        for s in await hub.planner.libraries() {
            let title = s == .local ? HomeSections.folderTitle : "From \(s.sourceId.displayName)"
            shelf(title, hub.randomTracks(s, 20))
        }
        return shelves.nonEmptyShelves
    }

    /// Personal shelves from local history and every connected scrobbling service with recommendations enabled; cached 1 h.
    func buildDiscover() async throws -> [Shelf] {
        try requireYouTubeForDiscover()
        let recent = await history.recentVideoIDs(limit: 50)
        let profile = history.activeProfile
        let recTargets: [any ScrobbleTarget]
        if let scrobble {
            recTargets = scrobble.recommendationTargets
        } else if lastfm.hasSession {
            recTargets = [LastFmTarget(client: lastfm)]
        } else {
            recTargets = []
        }
        let recSig = recTargets.map(\.id).joined(separator: ",")
        let base = "yt:\(profile.rawValue):\(recSig):discover"
        let key = "\(base):\(recent.first ?? "")"
        if let e = cache.entry(key), e.expiresAt > clock.unixNow(), let data = e.value.data(using: .utf8),
           let cached = try? JSONDecoder().decode([Shelf].self, from: data) { return cached }
        // Each new song played would otherwise recompute these shelves on the next Home visit: keep the last ones
        // for `discoverMinAge` (docs/YOUTUBE-BUDGET.md).
        if let e = cache.entry("\(base):latest"), e.expiresAt > clock.unixNow(), let data = e.value.data(using: .utf8),
           let cached = try? JSONDecoder().decode([Shelf].self, from: data) { return cached }
        let exclude = Set(recent)
        var shelves: [Shelf] = []
        if let last = recent.first, let seed = tracks.track(last) {
            let recs = try await recommender.forTrack(seed, limit: 20, exclude: exclude)
            if !recs.isEmpty { shelves.append(Shelf(title: "Because you played \(seed.title)", items: recs.map(HomeItem.song))) }
        }
        if profile == .main {
            for target in recTargets {
                let refs = (try? await target.recommendedTracks(limit: 24)) ?? []
                guard !refs.isEmpty else { continue }
                var found = await recommender.resolveMany(refs.map { ($0.artist, $0.title) }).filter { !exclude.contains($0.videoId) }
                var seen = Set<String>()
                found = found.filter { seen.insert($0.videoId).inserted }
                if !found.isEmpty {
                    shelves.append(Shelf(title: "\(target.displayName) picks for you", items: found.map(HomeItem.song)))
                }
            }
        }
        shelves = shelves.nonEmptyShelves
        if let data = try? JSONEncoder().encode(shelves), let s = String(data: data, encoding: .utf8) {
            cache.put(key, value: s, expiresAt: clock.unixNow() + Self.discoverTTL)
            cache.put("\(base):latest", value: s, expiresAt: clock.unixNow() + Self.discoverMinAge)
        }
        return shelves
    }

    func requireYouTubeForDiscover() throws {
        if !youtubeEnabled { throw YTPError.notConfigured(DeferredResolver.youtubeOffMessage) }
    }
}
