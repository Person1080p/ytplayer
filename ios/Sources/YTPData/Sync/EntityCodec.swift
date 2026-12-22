import Foundation
import YTPCore

/// Local read (for push) and apply (for pull and import) per entity (docs/SYNC.md §3.5, §4.4). Triggers are muted by the
/// caller while applying; `apply` only writes entity tables, never `sync_index`.
public struct EntityCodec: Sendable {
    public let db: SQLiteDatabase
    /// The server stores thumbnails in its native format, so only the phone maps them.
    let mapThumbnails: Bool
    /// App support base directory (`playlist-covers/`, `custom-art/`). Nil in tests without disk paths.
    let baseDirectory: URL?
    public init(db: SQLiteDatabase, mapThumbnails: Bool = true, baseDirectory: URL? = nil) {
        self.db = db; self.mapThumbnails = mapThumbnails; self.baseDirectory = baseDirectory
    }

    func wire(_ t: Track?) -> Track? { mapThumbnails ? ThumbnailMapping.wire(t) : t }
    func local(_ t: Track?) -> Track? { mapThumbnails ? ThumbnailMapping.local(t) : t }
    func wireURL(_ s: String?) -> String? { mapThumbnails ? ThumbnailMapping.toWire(s) : s }
    func localURL(_ s: String?) -> String? { mapThumbnails ? ThumbnailMapping.toLocal(s) : s }

    public static let sep = "\u{1F}"
    static let maxRawCoverBytes = 380 * 1024
    static let maxWireCoverBytes = 2 * 1024 * 1024

    public enum ReadResult: Sendable { case data(JSONValue), gone, invalid(String) }
    public enum ApplyResult: Sendable, Equatable { case applied, invalid(String) }

    // MARK: Kind & Image Helpers

    static func toWireFilterKind(_ local: String) -> String {
        switch local {
        case "hidden_track": return "hide"
        case "disliked_track": return "dislike"
        case "blocked_artist": return "block_artist"
        default: return local
        }
    }

    static func toLocalFilterKind(_ wire: String) -> String {
        switch wire {
        case "hide": return "hidden_track"
        case "dislike": return "disliked_track"
        case "block_artist": return "blocked_artist"
        default: return wire
        }
    }

    private static func detectImageMime(_ data: Data) -> String {
        if data.count >= 8, data[0] == 0x89, data[1] == 0x50, data[2] == 0x4E, data[3] == 0x47 { return "image/png" }
        if data.count >= 12,
           data[0] == 0x52, data[1] == 0x49, data[2] == 0x46, data[3] == 0x46,
           data[8] == 0x57, data[9] == 0x45, data[10] == 0x42, data[11] == 0x50 { return "image/webp" }
        return "image/jpeg"
    }

    private static func encodeFileToDataURI(_ url: URL, maxBytes: Int = maxRawCoverBytes) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.intValue,
              size > 0, size <= maxBytes,
              let data = try? Data(contentsOf: url),
              !data.isEmpty, data.count <= maxBytes else { return nil }
        let mime = detectImageMime(data)
        return "data:\(mime);base64,\(data.base64EncodedString())"
    }

    static func decodeDataURI(_ uri: String) -> Data? {
        guard uri.hasPrefix("data:image/"), let range = uri.range(of: ";base64,") else { return nil }
        return Data(base64Encoded: String(uri[range.upperBound...]), options: .ignoreUnknownCharacters)
    }

    private func encodePlaylistCover(_ coverPath: String?) -> String? {
        guard let path = coverPath?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty else { return nil }
        if path.hasPrefix("data:image/") || path.hasPrefix("http://") || path.hasPrefix("https://") || path.hasPrefix("/api/") {
            return path.utf8.count <= Self.maxWireCoverBytes ? path : nil
        }
        let url: URL?
        if path.hasPrefix("/") {
            url = URL(fileURLWithPath: path)
        } else if let base = baseDirectory {
            url = base.appendingPathComponent(path)
        } else {
            url = nil
        }
        guard let url else { return nil }
        return Self.encodeFileToDataURI(url)
    }

    private func decodePlaylistCover(_ coverData: String?, playlistId: Int) -> String? {
        guard let raw = coverData?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        if raw.hasPrefix("data:image/") {
            if let base = baseDirectory, let bytes = Self.decodeDataURI(raw), !bytes.isEmpty {
                let dir = base.appendingPathComponent("playlist-covers", isDirectory: true)
                let file = dir.appendingPathComponent("\(playlistId).jpg")
                do {
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    try bytes.write(to: file, options: .atomic)
                    return "playlist-covers/\(playlistId).jpg"
                } catch {
                    return raw
                }
            }
            return raw
        }
        return localURL(raw)
    }

    private func encodeCustomArtURL(_ rawURL: String) -> String? {
        guard rawURL.hasPrefix(ArtworkResolver.customPrefix) else { return wireURL(rawURL) }
        let name = String(rawURL.dropFirst(ArtworkResolver.customPrefix.count))
        guard let base = baseDirectory, !name.isEmpty, !name.contains("/"), !name.contains("\\"), !name.contains("..") else { return nil }
        let file = base.appendingPathComponent("custom-art", isDirectory: true).appendingPathComponent(name)
        return Self.encodeFileToDataURI(file)
    }

    private func decodeArtworkOverrideURL(_ wireURL: String?, videoId: String) -> String? {
        guard let raw = wireURL?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        if raw.hasPrefix("data:image/") {
            if let base = baseDirectory, let bytes = Self.decodeDataURI(raw), !bytes.isEmpty {
                let dir = base.appendingPathComponent("custom-art", isDirectory: true)
                let safe = String(videoId.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : "_" }.prefix(40))
                let filename = "sync-\(safe.isEmpty ? "art" : safe).jpg"
                let file = dir.appendingPathComponent(filename)
                do {
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    try bytes.write(to: file, options: .atomic)
                    return ArtworkResolver.customPrefix + filename
                } catch {
                    return raw
                }
            }
            return raw
        }
        return localURL(raw)
    }

    // MARK: Validation

    static func validId(_ s: String) -> Bool {
        (1...64).contains(s.utf8.count) && s.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || $0 == 45 || $0 == 95 }
    }
    static func validUID(_ s: String) -> Bool {
        s.utf8.count == 32 && s.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
    }
    static func validTrack(_ t: Track?) -> Bool {
        guard let t else { return true }
        return validId(t.videoId) && t.title.count <= 1000 && t.artist.count <= 1000 && (t.thumbnail?.count ?? 0) <= 2048
    }
    static func validCoverData(_ s: String) -> Bool {
        s.utf8.count <= maxWireCoverBytes && (s.hasPrefix("data:image/") || s.hasPrefix("https://") || s.hasPrefix("http://") || s.hasPrefix("/api/"))
    }

    static func decode<T: Decodable>(_ type: T.Type, _ v: JSONValue?) -> T? {
        guard let v, !v.isNull else { return nil }
        return try? JSONDecoder().decode(type, from: v.encoded())
    }

    static func json<T: Encodable>(_ v: T) -> JSONValue {
        guard let d = try? JSONEncoder().encode(v), let j = try? JSONValue.parse(d) else { return .null }
        return j
    }

    /// nil = fine.
    public static func validate(_ c: SyncChange) -> String? {
        guard let entity = SyncEntity(rawValue: c.entity) else { return "unknown entity" }
        if c.deleted { return keyError(entity, c.key) }
        switch entity {
        case .liked:
            guard let d = decode(LikedData.self, c.data) else { return "bad liked data" }
            guard (1...64).contains(d.provider.count), (1...512).contains(d.providerId.count) else { return "bad liked key" }
            guard d.title.count <= 1000, d.artist.count <= 1000 else { return "too long" }
            guard ["matched", "unmatched", "error", "deferred", "manual"].contains(d.status) else { return "bad status" }
            if let v = d.videoId, !validId(v) { return "bad video id" }
            guard c.key == d.provider + sep + d.providerId else { return "key mismatch" }
            guard validTrack(d.track) else { return "bad track" }
        case .playlist:
            guard let d = decode(PlaylistData.self, c.data) else { return "bad playlist data" }
            guard validUID(d.uid), d.uid == c.key else { return "bad playlist uid" }
            let name = d.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard (1...200).contains(name.count) else { return "bad playlist name" }
            guard d.items.count <= 10_000, d.tracks.count <= 10_000, d.items.allSatisfy(validId), d.tracks.allSatisfy({ validTrack($0) }) else { return "bad playlist items" }
            if let fuid = d.folderUid, !validUID(fuid) { return "bad folder uid" }
            if let desc = d.description, desc.count > 4000 { return "description too long" }
            if let cover = d.coverData, !cover.isEmpty, !validCoverData(cover) { return "bad cover data" }
        case .playlistFolder:
            guard let d = decode(PlaylistFolderData.self, c.data) else { return "bad playlist folder data" }
            guard validUID(d.uid), d.uid == c.key else { return "bad playlist folder uid" }
            let name = d.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard (1...200).contains(name.count) else { return "bad folder name" }
        case .pin:
            guard let d = decode(PinData.self, c.data) else { return "bad pin data" }
            guard (1...64).contains(d.kind.count), !d.kind.contains(sep), (1...256).contains(d.itemId.count),
                  c.key == d.kind + sep + d.itemId else { return "bad pin key" }
            guard d.title.count <= 1000, (d.subtitle?.count ?? 0) <= 1000, (d.thumbnail?.count ?? 0) <= 2048 else { return "too long" }
        case .contentFilter:
            guard let d = decode(ContentFilterData.self, c.data) else { return "bad content filter data" }
            guard ["hide", "dislike", "block_artist"].contains(d.kind) else { return "bad filter kind" }
            guard (1...256).contains(d.target.count), d.label.count <= 1000, c.key == d.kind + sep + d.target else { return "bad content filter key" }
        case .followedArtist:
            guard let d = decode(FollowedArtistData.self, c.data) else { return "bad followed artist data" }
            guard d.artistKey == c.key, (1...256).contains(d.artistKey.count), (1...1000).contains(d.name.count),
                  (d.channelId?.count ?? 0) <= 256, (d.thumbnail?.count ?? 0) <= 2048 else { return "bad followed artist" }
        case .newRelease:
            guard let d = decode(NewReleaseData.self, c.data) else { return "bad new release data" }
            guard d.id == c.key, (1...256).contains(d.id.count), d.title.count <= 1000, d.artistName.count <= 1000,
                  (1...64).contains(d.kind.count), (d.artistId?.count ?? 0) <= 256, (d.year?.count ?? 0) <= 32,
                  (d.thumbnail?.count ?? 0) <= 2048, (d.browseId?.count ?? 0) <= 256 else { return "bad new release" }
        case .searchHistory:
            guard let d = decode(SearchHistoryData.self, c.data) else { return "bad search history data" }
            guard d.query == c.key, (1...500).contains(d.query.count), d.searchedAt >= 0 else { return "bad search history" }
        case .artworkOverride:
            guard let d = decode(ArtworkOverrideData.self, c.data) else { return "bad artwork override data" }
            guard d.videoId == c.key, validId(d.videoId), ["custom", "original"].contains(d.mode), d.source.count <= 64 else { return "bad artwork override" }
            if d.mode == "custom" {
                guard let u = d.url, !u.isEmpty, validCoverData(u) else { return "bad artwork override url" }
            }
        case .scrobblePlaylist:
            guard let d = decode(ScrobblePlaylistData.self, c.data) else { return "bad scrobble playlist data" }
            guard d.id == c.key, (1...256).contains(d.id.count), (1...64).contains(d.service.count), (1...256).contains(d.remoteId.count),
                  d.name.count <= 1000, (d.creator?.count ?? 0) <= 1000, (d.thumbnail?.count ?? 0) <= 2048,
                  d.tracks.count <= 10_000, d.tracks.allSatisfy({ validTrack($0) }) else { return "bad scrobble playlist" }
        case .videoOverride:
            guard let d = decode(VideoOverrideData.self, c.data) else { return "bad video override data" }
            guard d.videoId == c.key, validId(d.videoId), validId(d.targetId) else { return "bad video override" }
        case .plexMatch:
            guard let d = decode(PlexMatchData.self, c.data) else { return "bad plex match data" }
            guard d.videoId == c.key, validId(d.videoId), (d.ratingKey?.count ?? 0) <= 256, (d.partKey?.count ?? 0) <= 1024,
                  (d.codec?.count ?? 0) <= 64, (d.title?.count ?? 0) <= 1000, (d.artist?.count ?? 0) <= 1000 else { return "bad plex match" }
        case .sourceMatch:
            guard let d = decode(SourceMatchData.self, c.data) else { return "bad source match data" }
            guard c.key == d.source + sep + d.videoId, (1...64).contains(d.source.count), validId(d.videoId),
                  (d.itemId?.count ?? 0) <= 256, (d.codec?.count ?? 0) <= 64, (d.title?.count ?? 0) <= 1000,
                  (d.artist?.count ?? 0) <= 1000 else { return "bad source match" }
        case .missingAudio:
            guard let d = decode(MissingAudioData.self, c.data) else { return "bad missing audio data" }
            guard d.videoId == c.key, validId(d.videoId), d.reason.count <= 1000 else { return "bad missing audio" }
        case .linked:
            guard let d = decode(LinkedData.self, c.data), d.id == c.key, (1...128).contains(d.id.count),
                  d.id.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || $0 == 45 || $0 == 95 }) else { return "bad linked playlist" }
        case .spotify:
            guard let d = decode(SpotifyData.self, c.data), d.id == c.key, d.playlist.id == d.id, (1...64).contains(d.id.count),
                  d.id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return "bad spotify playlist" }
            guard d.playlist.tracks.allSatisfy({ validTrack($0) }) else { return "bad track" }
        case .history:
            guard let d = decode(HistoryData.self, c.data) else { return "bad history data" }
            guard ["main", "fresh"].contains(d.profile), validId(d.videoId), d.playedAt > 0, (1...32).contains(d.source.count),
                  c.key == [d.profile, d.videoId, String(d.playedAt)].joined(separator: sep), validTrack(d.track) else { return "bad history entry" }
        case .setting:
            guard SettingsKey.syncedSettingsKeys.contains(c.key), let d = decode(SettingData.self, c.data) else { return "bad setting" }
            if d.value.count > 8192 { return "setting too long" }
        }
        return nil
    }

    private static func keyError(_ e: SyncEntity, _ key: String) -> String? {
        let parts = key.split(separator: Character(sep), omittingEmptySubsequences: false)
        switch e {
        case .liked: return key.contains(sep) ? nil : "bad liked key"
        case .playlist: return validUID(key) ? nil : "bad playlist uid"
        case .playlistFolder: return validUID(key) ? nil : "bad playlist folder uid"
        case .pin: return parts.count == 2 && !parts[0].isEmpty && !parts[1].isEmpty ? nil : "bad pin key"
        case .contentFilter: return parts.count == 2 && ["hide", "dislike", "block_artist"].contains(String(parts[0])) && !parts[1].isEmpty ? nil : "bad content filter key"
        case .followedArtist, .newRelease, .scrobblePlaylist: return (1...256).contains(key.count) ? nil : "bad key"
        case .searchHistory: return (1...500).contains(key.count) ? nil : "bad key"
        case .artworkOverride, .videoOverride, .plexMatch, .missingAudio: return validId(key) ? nil : "bad video id"
        case .sourceMatch: return parts.count == 2 && !parts[0].isEmpty && validId(String(parts[1])) ? nil : "bad source match key"
        case .history: return parts.count == 3 ? nil : "bad history key"
        case .setting: return SettingsKey.syncedSettingsKeys.contains(key) ? nil : "bad setting"
        case .linked, .spotify: return key.isEmpty ? "bad key" : nil
        }
    }

    // MARK: Read (push)

    func track(_ videoId: String?) -> Track? {
        guard let videoId else { return nil }
        guard let r = try? db.queryOne("SELECT video_id,title,artist,album,duration,thumbnail FROM tracks WHERE video_id=?1", [videoId]) else { return nil }
        return TrackRepository.track(from: r)
    }

    public func read(entity: String, key: String) -> ReadResult {
        guard let e = SyncEntity(rawValue: entity) else { return .invalid("unknown entity") }
        let parts = key.split(separator: Character(Self.sep), omittingEmptySubsequences: false).map(String.init)
        do {
            switch e {
            case .liked:
                guard parts.count == 2 else { return .invalid("bad key") }
                guard let r = try db.queryOne("SELECT title,artist,album,duration,video_id,status,added_at FROM liked WHERE provider=?1 AND provider_id=?2", [parts[0], parts[1]])
                else { return .gone }
                let vid = r[4].text
                return .data(Self.json(LikedData(provider: parts[0], providerId: parts[1], title: r[0].text ?? "", artist: r[1].text ?? "",
                                                 album: r[2].text, duration: r[3].int.map { Int($0) }, videoId: vid, status: r[5].text ?? "unmatched",
                                                 addedAt: Int(r[6].int ?? 0), track: wire(track(vid)))))
            case .playlist:
                guard let r = try db.queryOne("SELECT id,name,created_at,updated_at FROM playlists WHERE uid=?1", [key]) else { return .gone }
                let id = r[0].int ?? 0
                let items = try db.query("SELECT video_id FROM playlist_items WHERE playlist_id=?1 ORDER BY pos", [id]).compactMap { $0[0].text }
                var seen = Set<String>()
                let tracks = items.filter { seen.insert($0).inserted }.compactMap { wire(track($0)) }
                let meta = try db.queryOne("""
                    SELECT m.description, m.cover_path, f.uid, m.pinned, m.pinned_at
                    FROM playlist_meta m LEFT JOIN playlist_folders f ON f.id = m.folder_id
                    WHERE m.playlist_id=?1
                    """, [id])
                let desc = meta?[0].text
                let cover = encodePlaylistCover(meta?[1].text)
                let folderUid = meta?[2].text
                let pinned = meta.map { ($0[3].int ?? 0) != 0 } ?? false
                let pinnedAt = meta.map { Int($0[4].int ?? 0) } ?? 0
                return .data(Self.json(PlaylistData(uid: key, name: r[1].text ?? "", createdAt: Int(r[2].int ?? 0), updatedAt: Int(r[3].int ?? 0),
                                                    items: items, tracks: tracks, folderUid: folderUid, description: desc, coverData: cover,
                                                    pinned: pinned, pinnedAt: pinnedAt)))
            case .playlistFolder:
                guard let r = try db.queryOne("SELECT name, sort_order, created_at FROM playlist_folders WHERE uid=?1", [key]) else { return .gone }
                return .data(Self.json(PlaylistFolderData(uid: key, name: r[0].text ?? "", position: Int(r[1].int ?? 0), createdAt: Int(r[2].int ?? 0))))
            case .pin:
                guard parts.count == 2 else { return .invalid("bad key") }
                let kind = parts[0], wireItemId = parts[1]
                let row: SQLRow?
                if kind == "playlist" {
                    if let pid = try db.queryOne("SELECT id FROM playlists WHERE uid=?1", [wireItemId])?[0].int {
                        row = try db.queryOne("SELECT title, subtitle, thumbnail, pinned_at FROM pinned_items WHERE kind='playlist' AND item_id=?1", [String(pid)])
                            ?? db.queryOne("SELECT title, subtitle, thumbnail, pinned_at FROM pinned_items WHERE kind='playlist' AND item_id=?1", [wireItemId])
                    } else {
                        row = try db.queryOne("SELECT title, subtitle, thumbnail, pinned_at FROM pinned_items WHERE kind='playlist' AND item_id=?1", [wireItemId])
                    }
                } else {
                    row = try db.queryOne("SELECT title, subtitle, thumbnail, pinned_at FROM pinned_items WHERE kind=?1 AND item_id=?2", [kind, wireItemId])
                }
                guard let r = row else { return .gone }
                return .data(Self.json(PinData(kind: kind, itemId: wireItemId, title: r[0].text ?? "", subtitle: r[1].text,
                                               thumbnail: wireURL(r[2].text), pinnedAt: Int(r[3].int ?? 0))))
            case .contentFilter:
                guard parts.count == 2 else { return .invalid("bad key") }
                let wireKind = parts[0], target = parts[1]
                let localKind = Self.toLocalFilterKind(wireKind)
                guard let r = try db.queryOne("SELECT label, created_at FROM content_filters WHERE kind=?1 AND key=?2", [localKind, target])
                    ?? db.queryOne("SELECT label, created_at FROM content_filters WHERE kind=?1 AND key=?2", [wireKind, target])
                else { return .gone }
                return .data(Self.json(ContentFilterData(kind: wireKind, target: target, label: r[0].text ?? "", createdAt: Int(r[1].int ?? 0))))
            case .followedArtist:
                guard let r = try db.queryOne("SELECT artist_id, name, thumbnail, followed_at, last_checked_at FROM followed_artists WHERE artist_key=?1", [key])
                else { return .gone }
                return .data(Self.json(FollowedArtistData(artistKey: key, channelId: r[0].text, name: r[1].text ?? "",
                                                          thumbnail: wireURL(r[2].text), followedAt: Int(r[3].int ?? 0), lastChecked: Int(r[4].int ?? 0))))
            case .newRelease:
                guard let r = try db.queryOne("SELECT artist_id, artist_name, title, kind, year, thumbnail, discovered_at, seen FROM new_releases WHERE id=?1", [key])
                else { return .gone }
                return .data(Self.json(NewReleaseData(id: key, artistId: r[0].text, artistName: r[1].text ?? "", title: r[2].text ?? "",
                                                      kind: r[3].text ?? "album", year: r[4].text, thumbnail: wireURL(r[5].text),
                                                      browseId: key, discoveredAt: Int(r[6].int ?? 0), seen: (r[7].int ?? 0) != 0)))
            case .searchHistory:
                guard let r = try db.queryOne("SELECT searched_at FROM search_history WHERE query=?1", [key]) else { return .gone }
                return .data(Self.json(SearchHistoryData(query: key, searchedAt: Int(r[0].int ?? 0))))
            case .artworkOverride:
                guard let r = try db.queryOne("SELECT url, source, at FROM artwork_overrides WHERE video_id=?1", [key]) else { return .gone }
                let rawURL = r[0].text?.isEmpty == false ? r[0].text : nil
                let source = r[1].text ?? ArtworkOverride.originalSource
                let at = Int(r[2].int ?? 0)
                if rawURL == nil || source == ArtworkOverride.originalSource {
                    return .data(Self.json(ArtworkOverrideData(videoId: key, mode: "original", url: nil, source: source, updatedAt: at)))
                }
                guard let outURL = encodeCustomArtURL(rawURL!), !outURL.isEmpty else {
                    return .invalid("custom artwork file unavailable")
                }
                return .data(Self.json(ArtworkOverrideData(videoId: key, mode: "custom", url: outURL, source: source, updatedAt: at)))
            case .scrobblePlaylist:
                guard let r = try db.queryOne("SELECT service, remote_id, name, creator, thumbnail, count, data, synced_at, added_at FROM scrobble_playlists WHERE id=?1", [key])
                else { return .gone }
                let rawData = Data((r[6].text ?? "").utf8)
                let decodedTracks: [Track]
                if let p = try? JSONDecoder().decode(ScrobblePlaylist.self, from: rawData) {
                    decodedTracks = p.tracks
                } else if let list = try? JSONDecoder().decode([Track].self, from: rawData) {
                    decodedTracks = list
                } else {
                    return .invalid("undecodable scrobble playlist data")
                }
                let tracks = decodedTracks.map { wire($0)! }
                return .data(Self.json(ScrobblePlaylistData(id: key, service: r[0].text ?? "", remoteId: r[1].text ?? "",
                                                            name: r[2].text ?? "", creator: r[3].text, thumbnail: wireURL(r[4].text),
                                                            count: Int(r[5].int ?? Int64(tracks.count)), tracks: tracks,
                                                            syncedAt: Int(r[7].int ?? 0), addedAt: Int(r[8].int ?? 0))))
            case .videoOverride:
                guard let r = try db.queryOne("SELECT target_id, at FROM video_overrides WHERE video_id=?1", [key]) else { return .gone }
                return .data(Self.json(VideoOverrideData(videoId: key, targetId: r[0].text ?? "", at: Int(r[1].int ?? 0))))
            case .plexMatch:
                guard let r = try db.queryOne("SELECT matched, rating_key, part_key, codec, title, artist, checked_at, manual, version FROM plex_matches WHERE video_id=?1 AND manual=1", [key])
                else { return .gone }
                return .data(Self.json(PlexMatchData(videoId: key, matched: (r[0].int ?? 0) != 0, ratingKey: r[1].text, partKey: r[2].text,
                                                     codec: r[3].text, title: r[4].text, artist: r[5].text,
                                                     checkedAt: Int(r[6].int ?? 0), manual: (r[7].int ?? 0) != 0, version: Int(r[8].int ?? 0))))
            case .sourceMatch:
                guard parts.count == 2 else { return .invalid("bad key") }
                guard let r = try db.queryOne("SELECT matched, item_id, codec, title, artist, checked_at, manual, version FROM source_matches WHERE source=?1 AND video_id=?2 AND manual=1", [parts[0], parts[1]])
                else { return .gone }
                return .data(Self.json(SourceMatchData(source: parts[0], videoId: parts[1], matched: (r[0].int ?? 0) != 0, itemId: r[1].text,
                                                       codec: r[2].text, title: r[3].text, artist: r[4].text,
                                                       checkedAt: Int(r[5].int ?? 0), manual: (r[6].int ?? 0) != 0, version: Int(r[7].int ?? 0))))
            case .missingAudio:
                guard let r = try db.queryOne("SELECT reason, at FROM missing_audio WHERE video_id=?1", [key]) else { return .gone }
                return .data(Self.json(MissingAudioData(videoId: key, reason: r[0].text ?? "", at: Int(r[1].int ?? 0))))
            case .linked:
                guard let r = try db.queryOne("SELECT title,subtitle,thumbnail,added_at FROM linked_playlists WHERE id=?1", [key]) else { return .gone }
                return .data(Self.json(LinkedData(id: key, title: r[0].text ?? "", subtitle: r[1].text, thumbnail: wireURL(r[2].text), addedAt: Int(r[3].int ?? 0))))
            case .spotify:
                guard let r = try db.queryOne("SELECT name,owner,thumbnail,count,data,synced_at,added_at FROM spotify_playlists WHERE id=?1", [key]) else { return .gone }
                guard var p = try? JSONDecoder().decode(SpotifyPlaylist.self, from: Data((r[4].text ?? "").utf8)) else { return .invalid("undecodable spotify data") }
                p.tracks = p.tracks.map { wire($0)! }
                return .data(Self.json(SpotifyData(id: key, name: r[0].text ?? "", owner: r[1].text, thumbnail: r[2].text, count: Int(r[3].int ?? 0),
                                                   syncedAt: Int(r[5].int ?? 0), addedAt: Int(r[6].int ?? 0), playlist: p)))
            case .history:
                guard parts.count == 3, let at = Int(parts[2]) else { return .invalid("bad key") }
                guard let r = try db.queryOne("SELECT source FROM history WHERE profile=?1 AND video_id=?2 AND played_at=?3 LIMIT 1", [parts[0], parts[1], at])
                else { return .gone }
                return .data(Self.json(HistoryData(profile: parts[0], videoId: parts[1], playedAt: at, source: r[0].text ?? "", track: wire(track(parts[1])))))
            case .setting:
                guard let r = try db.queryOne("SELECT value FROM settings WHERE key=?1", [key]) else { return .gone }
                return .data(Self.json(SettingData(value: r[0].text ?? "")))
            }
        } catch {
            return .invalid("read failed")
        }
    }

    // MARK: Apply (pull, import)

    func upsertTrack(_ t: Track?, now: Int) throws {
        guard let t = local(t) else { return }
        try db.execute("""
            INSERT INTO tracks(video_id,title,artist,album,duration,thumbnail,updated_at) VALUES(?1,?2,?3,?4,?5,?6,?7)
            ON CONFLICT(video_id) DO UPDATE SET
              title=excluded.title,
              artist=CASE WHEN excluded.artist<>'' THEN excluded.artist ELSE tracks.artist END,
              album=COALESCE(excluded.album, tracks.album),
              duration=COALESCE(excluded.duration, tracks.duration),
              thumbnail=COALESCE(excluded.thumbnail, tracks.thumbnail),
              updated_at=excluded.updated_at
            """, [t.videoId, t.title, t.artist, t.album, t.duration, t.thumbnail, now])
    }

    /// Links a playlist's `folder_id` by UID after cross-page folder arrival (call inside a muted transaction).
    func resolvePlaylistFolder(playlistUid: String, folderUid: String) throws {
        guard let pid = try db.queryOne("SELECT id FROM playlists WHERE uid=?1", [playlistUid])?[0].int,
              let fid = try db.queryOne("SELECT id FROM playlist_folders WHERE uid=?1", [folderUid])?[0].int else { return }
        try db.execute("""
            INSERT INTO playlist_meta(playlist_id, description, cover_path, folder_id, pinned, pinned_at)
            VALUES(?1, NULL, NULL, ?2, 0, 0)
            ON CONFLICT(playlist_id) DO UPDATE SET folder_id=excluded.folder_id
            """, [pid, fid])
    }

    /// Validates and applies one remote change to the entity tables. Call inside a muted transaction.
    public func apply(_ c: SyncChange, now: Int) throws -> ApplyResult {
        if let err = Self.validate(c) { return .invalid(err) }
        guard let e = SyncEntity(rawValue: c.entity) else { return .invalid("unknown entity") }
        let parts = c.key.split(separator: Character(Self.sep), omittingEmptySubsequences: false).map(String.init)
        if c.deleted {
            switch e {
            case .liked: try db.execute("DELETE FROM liked WHERE provider=?1 AND provider_id=?2", [parts[0], parts[1]])
            case .playlist:
                try db.execute("DELETE FROM playlist_meta WHERE playlist_id=(SELECT id FROM playlists WHERE uid=?1)", [c.key])
                try db.execute("DELETE FROM playlist_items WHERE playlist_id=(SELECT id FROM playlists WHERE uid=?1)", [c.key])
                try db.execute("DELETE FROM playlists WHERE uid=?1", [c.key])
            case .playlistFolder:
                try db.execute("UPDATE playlist_meta SET folder_id=NULL WHERE folder_id=(SELECT id FROM playlist_folders WHERE uid=?1)", [c.key])
                try db.execute("DELETE FROM playlist_folders WHERE uid=?1", [c.key])
            case .pin:
                let kind = parts[0], wireItemId = parts[1]
                if kind == "playlist", let pid = try db.queryOne("SELECT id FROM playlists WHERE uid=?1", [wireItemId])?[0].int {
                    try db.execute("DELETE FROM pinned_items WHERE kind='playlist' AND (item_id=?1 OR item_id=?2)", [String(pid), wireItemId])
                    try db.execute("UPDATE playlist_meta SET pinned=0, pinned_at=0 WHERE playlist_id=?1", [pid])
                } else {
                    try db.execute("DELETE FROM pinned_items WHERE kind=?1 AND item_id=?2", [kind, wireItemId])
                }
            case .contentFilter:
                let localKind = Self.toLocalFilterKind(parts[0])
                try db.execute("DELETE FROM content_filters WHERE (kind=?1 OR kind=?2) AND key=?3", [localKind, parts[0], parts[1]])
            case .followedArtist:
                try db.execute("DELETE FROM followed_artists WHERE artist_key=?1", [c.key])
            case .newRelease:
                try db.execute("DELETE FROM new_releases WHERE id=?1", [c.key])
            case .searchHistory:
                try db.execute("DELETE FROM search_history WHERE query=?1", [c.key])
            case .artworkOverride:
                try db.execute("DELETE FROM artwork_overrides WHERE video_id=?1", [c.key])
            case .scrobblePlaylist:
                try db.execute("DELETE FROM scrobble_playlists WHERE id=?1", [c.key])
            case .videoOverride:
                try db.execute("DELETE FROM video_overrides WHERE video_id=?1", [c.key])
            case .plexMatch:
                try db.execute("DELETE FROM plex_matches WHERE video_id=?1 AND manual=1", [c.key])
            case .sourceMatch:
                try db.execute("DELETE FROM source_matches WHERE source=?1 AND video_id=?2 AND manual=1", [parts[0], parts[1]])
            case .missingAudio:
                try db.execute("DELETE FROM missing_audio WHERE video_id=?1", [c.key])
            case .linked: try db.execute("DELETE FROM linked_playlists WHERE id=?1", [c.key])
            case .spotify: try db.execute("DELETE FROM spotify_playlists WHERE id=?1", [c.key])
            case .history: try db.execute("DELETE FROM history WHERE profile=?1 AND video_id=?2 AND played_at=?3", [parts[0], parts[1], Int(parts[2]) ?? 0])
            case .setting: try db.execute("DELETE FROM settings WHERE key=?1", [c.key])
            }
            return .applied
        }
        switch e {
        case .liked:
            let d = Self.decode(LikedData.self, c.data)!
            try upsertTrack(d.track, now: now)
            try db.execute("""
                INSERT INTO liked(provider,provider_id,title,artist,album,duration,video_id,status,added_at) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9)
                ON CONFLICT(provider,provider_id) DO UPDATE SET title=excluded.title, artist=excluded.artist, album=excluded.album,
                  duration=excluded.duration, video_id=excluded.video_id, status=excluded.status, added_at=excluded.added_at
                """, [d.provider, d.providerId, d.title, d.artist, d.album, d.duration, d.videoId, d.status, d.addedAt])
        case .playlist:
            let d = Self.decode(PlaylistData.self, c.data)!
            for t in d.tracks { try upsertTrack(t, now: now) }
            let name = d.name.trimmingCharacters(in: .whitespacesAndNewlines)
            var id = try db.queryOne("SELECT id FROM playlists WHERE uid=?1", [d.uid])?[0].int
            if let existing = id {
                try db.execute("UPDATE playlists SET name=?1, created_at=?2, updated_at=?3 WHERE id=?4", [name, d.createdAt, d.updatedAt, existing])
            } else {
                try db.execute("INSERT INTO playlists(name,created_at,updated_at,uid) VALUES(?1,?2,?3,?4)", [name, d.createdAt, d.updatedAt, d.uid])
                id = db.lastInsertRowID
            }
            try db.execute("DELETE FROM playlist_items WHERE playlist_id=?1", [id!])
            for (i, v) in d.items.enumerated() { try db.execute("INSERT INTO playlist_items(playlist_id,pos,video_id) VALUES(?1,?2,?3)", [id!, i, v]) }
            let hasFolder = c.data?["folderUid"] != nil
            let hasDesc = c.data?["description"] != nil
            let hasCover = c.data?["coverData"] != nil
            let hasPinned = c.data?["pinned"] != nil
            let hasPinnedAt = c.data?["pinnedAt"] != nil
            if hasFolder || hasDesc || hasCover || hasPinned || hasPinnedAt {
                let existing = try db.queryOne("SELECT description, cover_path, folder_id, pinned, pinned_at FROM playlist_meta WHERE playlist_id=?1", [id!])
                let trimmedDesc = d.description?.trimmingCharacters(in: .whitespacesAndNewlines)
                let finalDesc: String? = hasDesc ? ((trimmedDesc?.isEmpty == false) ? trimmedDesc : nil) : existing?[0].text
                let finalCover: String? = hasCover ? decodePlaylistCover(d.coverData, playlistId: Int(id!)) : existing?[1].text
                let finalFolder: Int64?
                if hasFolder {
                    if let fuid = d.folderUid {
                        finalFolder = try db.queryOne("SELECT id FROM playlist_folders WHERE uid=?1", [fuid])?[0].int
                    } else {
                        finalFolder = nil
                    }
                } else {
                    finalFolder = existing?[2].int
                }
                let finalPinned: Int64 = hasPinned ? ((d.pinned ?? false) ? 1 : 0) : (existing?[3].int ?? 0)
                let finalPinnedAt: Int64 = hasPinnedAt ? Int64(d.pinnedAt ?? 0) : (existing?[4].int ?? 0)
                try db.execute("""
                    INSERT INTO playlist_meta(playlist_id, description, cover_path, folder_id, pinned, pinned_at)
                    VALUES(?1,?2,?3,?4,?5,?6)
                    ON CONFLICT(playlist_id) DO UPDATE SET
                      description=excluded.description, cover_path=excluded.cover_path, folder_id=excluded.folder_id,
                      pinned=excluded.pinned, pinned_at=excluded.pinned_at
                    """, [id!, finalDesc, finalCover, finalFolder, finalPinned, finalPinnedAt])
            }
        case .playlistFolder:
            let d = Self.decode(PlaylistFolderData.self, c.data)!
            let name = d.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if let existing = try db.queryOne("SELECT id FROM playlist_folders WHERE uid=?1", [d.uid])?[0].int {
                try db.execute("UPDATE playlist_folders SET name=?1, sort_order=?2, created_at=?3 WHERE id=?4", [name, d.position, d.createdAt, existing])
            } else {
                try db.execute("INSERT INTO playlist_folders(name, sort_order, created_at, uid) VALUES(?1,?2,?3,?4)", [name, d.position, d.createdAt, d.uid])
            }
        case .pin:
            let d = Self.decode(PinData.self, c.data)!
            var localItemId = d.itemId
            var resolvedPlaylistId: Int64?
            if d.kind == "playlist" {
                guard let pid = try db.queryOne("SELECT id FROM playlists WHERE uid=?1", [d.itemId])?[0].int else {
                    return .invalid("playlist not found")
                }
                localItemId = String(pid)
                resolvedPlaylistId = pid
            }
            try db.execute("""
                INSERT INTO pinned_items(kind, item_id, title, subtitle, thumbnail, pinned_at) VALUES(?1,?2,?3,?4,?5,?6)
                ON CONFLICT(kind, item_id) DO UPDATE SET
                  title=excluded.title, subtitle=excluded.subtitle, thumbnail=excluded.thumbnail, pinned_at=excluded.pinned_at
                """, [d.kind, localItemId, d.title, d.subtitle, localURL(d.thumbnail), d.pinnedAt])
            if let pid = resolvedPlaylistId {
                try db.execute("""
                    INSERT INTO playlist_meta(playlist_id, description, cover_path, folder_id, pinned, pinned_at)
                    VALUES(?1, NULL, NULL, NULL, 1, ?2)
                    ON CONFLICT(playlist_id) DO UPDATE SET pinned=1, pinned_at=excluded.pinned_at
                    """, [pid, d.pinnedAt])
            }
        case .contentFilter:
            let d = Self.decode(ContentFilterData.self, c.data)!
            let localKind = Self.toLocalFilterKind(d.kind)
            try db.execute("""
                INSERT INTO content_filters(kind, key, label, created_at) VALUES(?1,?2,?3,?4)
                ON CONFLICT(kind, key) DO UPDATE SET label=excluded.label, created_at=excluded.created_at
                """, [localKind, d.target, d.label, d.createdAt])
        case .followedArtist:
            let d = Self.decode(FollowedArtistData.self, c.data)!
            try db.execute("""
                INSERT INTO followed_artists(artist_key, artist_id, name, thumbnail, followed_at, last_checked_at)
                VALUES(?1,?2,?3,?4,?5,?6)
                ON CONFLICT(artist_key) DO UPDATE SET
                  artist_id=COALESCE(excluded.artist_id, followed_artists.artist_id),
                  name=excluded.name,
                  thumbnail=COALESCE(excluded.thumbnail, followed_artists.thumbnail),
                  followed_at=excluded.followed_at,
                  last_checked_at=MAX(followed_artists.last_checked_at, excluded.last_checked_at)
                """, [d.artistKey, d.channelId, d.name, localURL(d.thumbnail), d.followedAt, d.lastChecked])
        case .newRelease:
            let d = Self.decode(NewReleaseData.self, c.data)!
            try db.execute("""
                INSERT INTO new_releases(id, title, artist_name, artist_id, kind, thumbnail, year, discovered_at, seen)
                VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9)
                ON CONFLICT(id) DO UPDATE SET
                  title=excluded.title, artist_name=excluded.artist_name, artist_id=excluded.artist_id,
                  kind=excluded.kind, thumbnail=excluded.thumbnail, year=excluded.year,
                  discovered_at=excluded.discovered_at, seen=excluded.seen
                """, [d.id, d.title, d.artistName, d.artistId, d.kind, localURL(d.thumbnail), d.year, d.discoveredAt, d.seen ? 1 : 0])
        case .searchHistory:
            let d = Self.decode(SearchHistoryData.self, c.data)!
            try db.execute("""
                INSERT INTO search_history(query, searched_at) VALUES(?1,?2)
                ON CONFLICT(query) DO UPDATE SET searched_at=excluded.searched_at
                """, [d.query, d.searchedAt])
        case .artworkOverride:
            let d = Self.decode(ArtworkOverrideData.self, c.data)!
            let localUrl: String?
            let source: String
            if d.mode == "original" || d.url == nil || d.url?.isEmpty == true {
                localUrl = nil
                source = d.source.isEmpty ? ArtworkOverride.originalSource : d.source
            } else {
                localUrl = decodeArtworkOverrideURL(d.url, videoId: d.videoId)
                source = d.source.isEmpty ? ArtworkOverride.customSource : d.source
            }
            try db.execute("""
                INSERT INTO artwork_overrides(video_id, url, source, at) VALUES(?1,?2,?3,?4)
                ON CONFLICT(video_id) DO UPDATE SET url=excluded.url, source=excluded.source, at=excluded.at
                """, [d.videoId, localUrl, source, d.updatedAt])
        case .scrobblePlaylist:
            let d = Self.decode(ScrobblePlaylistData.self, c.data)!
            let localTracks = d.tracks.map { local($0)! }
            for t in localTracks { try upsertTrack(t, now: now) }
            let localThumb = localURL(d.thumbnail)
            let pl = ScrobblePlaylist(id: d.id, serviceId: d.service, remoteId: d.remoteId, name: d.name,
                                      creator: d.creator, thumbnail: localThumb, tracks: localTracks, syncedAt: d.syncedAt)
            let blob = String(decoding: try JSONEncoder().encode(pl), as: UTF8.self)
            try db.execute("""
                INSERT INTO scrobble_playlists(id, service, remote_id, name, creator, thumbnail, count, data, synced_at, added_at)
                VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10)
                ON CONFLICT(id) DO UPDATE SET
                  service=excluded.service, remote_id=excluded.remote_id, name=excluded.name,
                  creator=excluded.creator, thumbnail=excluded.thumbnail, count=excluded.count,
                  data=excluded.data, synced_at=excluded.synced_at, added_at=excluded.added_at
                """, [d.id, d.service, d.remoteId, d.name, d.creator, localThumb, d.count, blob, d.syncedAt, d.addedAt])
        case .videoOverride:
            let d = Self.decode(VideoOverrideData.self, c.data)!
            try db.execute("""
                INSERT INTO video_overrides(video_id, target_id, at) VALUES(?1,?2,?3)
                ON CONFLICT(video_id) DO UPDATE SET target_id=excluded.target_id, at=excluded.at
                """, [d.videoId, d.targetId, d.at])
        case .plexMatch:
            let d = Self.decode(PlexMatchData.self, c.data)!
            try db.execute("""
                INSERT INTO plex_matches(video_id, matched, rating_key, part_key, codec, title, artist, checked_at, manual, version)
                VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10)
                ON CONFLICT(video_id) DO UPDATE SET
                  matched=excluded.matched, rating_key=excluded.rating_key, part_key=excluded.part_key,
                  codec=excluded.codec, title=excluded.title, artist=excluded.artist,
                  checked_at=excluded.checked_at, manual=excluded.manual, version=excluded.version
                """, [d.videoId, d.matched ? 1 : 0, d.ratingKey, d.partKey, d.codec, d.title, d.artist, d.checkedAt, d.manual ? 1 : 0, d.version])
        case .sourceMatch:
            let d = Self.decode(SourceMatchData.self, c.data)!
            try db.execute("""
                INSERT INTO source_matches(source, video_id, matched, item_id, codec, title, artist, checked_at, manual, version)
                VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10)
                ON CONFLICT(source, video_id) DO UPDATE SET
                  matched=excluded.matched, item_id=excluded.item_id, codec=excluded.codec,
                  title=excluded.title, artist=excluded.artist, checked_at=excluded.checked_at,
                  manual=excluded.manual, version=excluded.version
                """, [d.source, d.videoId, d.matched ? 1 : 0, d.itemId, d.codec, d.title, d.artist, d.checkedAt, d.manual ? 1 : 0, d.version])
        case .missingAudio:
            let d = Self.decode(MissingAudioData.self, c.data)!
            try db.execute("""
                INSERT INTO missing_audio(video_id, reason, at) VALUES(?1,?2,?3)
                ON CONFLICT(video_id) DO UPDATE SET reason=excluded.reason, at=excluded.at
                """, [d.videoId, d.reason, d.at])
        case .linked:
            let d = Self.decode(LinkedData.self, c.data)!
            try db.execute("""
                INSERT INTO linked_playlists(id,title,subtitle,thumbnail,added_at) VALUES(?1,?2,?3,?4,?5)
                ON CONFLICT(id) DO UPDATE SET title=excluded.title, subtitle=excluded.subtitle, thumbnail=excluded.thumbnail, added_at=excluded.added_at
                """, [d.id, d.title.isEmpty ? "Playlist" : d.title, d.subtitle, localURL(d.thumbnail), d.addedAt])
        case .spotify:
            var d = Self.decode(SpotifyData.self, c.data)!
            d.playlist.tracks = d.playlist.tracks.map { local($0)! }
            for t in d.playlist.tracks { try upsertTrack(t, now: now) }
            let blob = String(decoding: try JSONEncoder().encode(d.playlist), as: UTF8.self)
            try db.execute("""
                INSERT INTO spotify_playlists(id,name,owner,thumbnail,count,data,synced_at,added_at) VALUES(?1,?2,?3,?4,?5,?6,?7,?8)
                ON CONFLICT(id) DO UPDATE SET name=excluded.name, owner=excluded.owner, thumbnail=excluded.thumbnail, count=excluded.count,
                  data=excluded.data, synced_at=excluded.synced_at, added_at=excluded.added_at
                """, [d.id, d.name, d.owner, d.thumbnail, d.count, blob, d.syncedAt, d.addedAt])
        case .history:
            let d = Self.decode(HistoryData.self, c.data)!
            try upsertTrack(d.track, now: now)
            try db.execute("""
                INSERT INTO history(video_id,played_at,source,scrobbled,yt_reported,profile)
                SELECT ?1,?2,?3,2,2,?4 WHERE NOT EXISTS (SELECT 1 FROM history WHERE profile=?4 AND video_id=?1 AND played_at=?2)
                """, [d.videoId, d.playedAt, d.source, d.profile])
        case .setting:
            let d = Self.decode(SettingData.self, c.data)!
            try db.execute("INSERT INTO settings(key,value) VALUES(?1,?2) ON CONFLICT(key) DO UPDATE SET value=excluded.value", [c.key, d.value])
        }
        return .applied
    }

    /// §4.6: a pending local playlist with the same name and items as the remote one takes the remote uid.
    /// Call inside a muted transaction, before applying a remote playlist whose uid is unknown locally.
    func adoptLocalPlaylist(matching d: PlaylistData) throws -> Bool {
        let name = d.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let rows = try db.query("""
            SELECT p.id, p.uid FROM playlists p
            JOIN sync_index s ON s.entity='playlist' AND s.key=p.uid AND s.pending=1 AND s.deleted=0
            WHERE lower(trim(p.name))=?1
            """, [name])
        for r in rows {
            guard let id = r[0].int, let old = r[1].text else { continue }
            let items = try db.query("SELECT video_id FROM playlist_items WHERE playlist_id=?1 ORDER BY pos", [id]).compactMap { $0[0].text }
            if items == d.items {
                try db.execute("UPDATE playlists SET uid=?1 WHERE id=?2", [d.uid, id])
                try db.execute("DELETE FROM sync_index WHERE entity='playlist' AND key=?1", [old])
                return true
            }
        }
        return false
    }

    func playlistExists(uid: String) -> Bool {
        ((try? db.queryOne("SELECT 1 FROM playlists WHERE uid=?1", [uid])) ?? nil) != nil
    }

    func folderExists(uid: String) -> Bool {
        ((try? db.queryOne("SELECT 1 FROM playlist_folders WHERE uid=?1", [uid])) ?? nil) != nil
    }
}
