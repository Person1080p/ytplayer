import Foundation
import YTPCore

/// Plex: plex.tv PIN sign-in, servers, search, matching (`plex_matches`), stream URLs (spec-server 8.1/8.2).
public final class PlexClient: PlexService, MatchedLibrary, Sendable {
    public let id: LibrarySourceId = .plex
    static let product = "ytp"
    static let matcherVersion = 2
    static let pinURL = "https://plex.tv/api/v2/pins"
    /// iOS direct-play codecs (spec-playback 2.2): opus/vorbis/wma/ape go through the transcoder. `nil` tries direct.
    static let directCodecs: Set<String> = ["mp3", "aac", "m4a", "alac", "flac", "wav", "aiff", "pcm"]
    static let lossless: Set<String> = ["flac", "alac", "pcm", "wav", "aiff"]

    let db: SQLiteDatabase
    let http: any HTTPTransport
    let settings: any KeyValueStore
    let secrets: any SecretStore
    let clock: any Clock
    let changes: ChangeBroadcaster
    let matchStore: LibraryMatchStore

    public init(db: SQLiteDatabase, http: any HTTPTransport, settings: any KeyValueStore, secrets: any SecretStore,
                clock: any Clock, changes: ChangeBroadcaster) {
        self.db = db; self.http = http; self.settings = settings; self.secrets = secrets; self.clock = clock; self.changes = changes
        matchStore = LibraryMatchStore(db: db, source: .plex, clock: clock, version: Self.matcherVersion)
    }

    var clockRef: any Clock { clock }
    var noLongerThereMessage: String { "that track is no longer on the Plex server" }

    // MARK: Connection state

    func clientID() -> String {
        if let id = settings.string(SettingsKey.plexClientId), !id.isEmpty { return id }
        let id = UUID().uuidString.lowercased()
        settings.set(SettingsKey.plexClientId, id)
        return id
    }

    /// Server URL (no trailing slash) and token.
    func server() -> (url: String, token: String)? {
        guard let url = settings.string(SettingsKey.plexURL), !url.isEmpty,
              let token = secrets.secret(SecretKey.plexToken), !token.isEmpty else { return nil }
        return (url, token)
    }

    func isConfigured() -> Bool { server() != nil }

    /// Plex is on in the source list and a server is configured.
    public func enabled() -> Bool {
        isConfigured() && SourceList.parse(stored: settings.string(SettingsKey.sources), preferPlex: settings.string(SourceList.legacyPreferPlex))
            .contains { $0.id == .plex && $0.on }
    }

    public func info() async -> PlexInfo {
        let s = server()
        return PlexInfo(connected: s != nil, url: s?.url, loggedIn: !(secrets.secret(SecretKey.plexAccountToken) ?? "").isEmpty)
    }

    // MARK: plex.tv

    private func tvHeaders(token: String? = nil) -> [String: String] {
        var h = ["accept": "application/json", "X-Plex-Product": Self.product, "X-Plex-Client-Identifier": clientID()]
        if let token { h["X-Plex-Token"] = token }
        return h
    }

    private func tvSend(_ req: HTTPRequest) async throws -> JSONValue {
        let res = try await http.send(req)
        guard res.isSuccess else { throw YTPError.http(status: res.status, message: "plex.tv answered HTTP \(res.status)") }
        return try JSONValue.parse(res.body)
    }

    public func startPin() async throws -> PlexPin {
        guard let url = URL(string: Self.pinURL + "?strong=true") else { throw YTPError.badRequest("bad url") }
        let v = try await tvSend(HTTPRequest(method: .post, url: url, headers: tvHeaders(), timeout: 20))
        guard let pid = v["id"]?.intValue, let code = v["code"]?.stringValue else { throw YTPError.unavailable("plex.tv didn't return a PIN") }
        let cid = percentEncode(clientID())
        let authUrl = "https://app.plex.tv/auth#?clientID=\(cid)&code=\(percentEncode(code))&context%5Bdevice%5D%5Bproduct%5D=\(Self.product)"
        return PlexPin(id: pid, code: code, authUrl: authUrl)
    }

    public func checkPin(id: Int) async throws -> Bool {
        guard let url = URL(string: "\(Self.pinURL)/\(id)") else { return false }
        let v = try await tvSend(HTTPRequest(method: .get, url: url, headers: tvHeaders(), timeout: 20))
        guard let token = v["authToken"]?.stringValue, !token.isEmpty else { return false }
        secrets.setSecret(SecretKey.plexAccountToken, token)
        changes.publish(.plex)
        return true
    }

    public func servers() async throws -> [PlexServer] {
        guard let account = secrets.secret(SecretKey.plexAccountToken), !account.isEmpty else {
            throw YTPError.notConfigured("not logged in to plex.tv")
        }
        guard let url = URL(string: "https://plex.tv/api/v2/resources?includeHttps=1&includeRelay=1") else { return [] }
        let v = try await tvSend(HTTPRequest(method: .get, url: url, headers: tvHeaders(token: account), timeout: 20))
        return (v.arrayValue ?? []).compactMap { r in
            guard (r["provides"]?.stringValue ?? "").contains("server"), let name = r["name"]?.stringValue,
                  let cid = r["clientIdentifier"]?.stringValue else { return nil }
            let conns = (r["connections"]?.arrayValue ?? []).compactMap { c -> PlexServer.Connection? in
                guard let uri = c["uri"]?.stringValue else { return nil }
                return PlexServer.Connection(uri: uri, local: c["local"]?.boolValue ?? false, relay: c["relay"]?.boolValue ?? false)
            }
            return PlexServer(name: name, clientIdentifier: cid, accessToken: r["accessToken"]?.stringValue ?? account,
                              owned: r["owned"]?.boolValue ?? false, connections: conns)
        }
    }

    public func setServer(url: String, token: String) async throws {
        var base = url.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        guard let identity = URL(string: base + "/identity") else { throw YTPError.badRequest("could not reach plex server") }
        let res: HTTPResponse
        do {
            res = try await http.send(HTTPRequest(method: .get, url: identity, headers: ["accept": "application/json", "X-Plex-Token": token], timeout: 8))
        } catch {
            throw YTPError.unavailable("could not reach plex server")
        }
        guard res.isSuccess else { throw YTPError.unavailable("could not reach plex server") }
        settings.set(SettingsKey.plexURL, base)
        secrets.setSecret(SecretKey.plexToken, token)
        matchStore.clear()
        changes.publish(.plex)
    }

    public func disconnect() async {
        settings.set(SettingsKey.plexURL, nil)
        secrets.setSecret(SecretKey.plexToken, nil)
        secrets.setSecret(SecretKey.plexAccountToken, nil)
        matchStore.clear()
        changes.publish(.plex)
    }

    // MARK: Library calls

    private func serverRequest(_ path: String, query: [(String, String)] = [], timeout: Double = 8) throws -> HTTPRequest {
        guard let (url, token) = server() else { throw YTPError.notConfigured("Connect Plex in Settings first") }
        guard let full = URLEncoding.url(url + path, query: query) else { throw YTPError.badRequest("bad url") }
        return HTTPRequest(method: .get, url: full, headers: ["accept": "application/json", "X-Plex-Token": token], timeout: timeout)
    }

    /// `PlexHit.parse`: requires `Media[0].Part[0].key`.
    static func parse(_ m: JSONValue) -> LibraryItem? {
        guard let rk = m["ratingKey"]?.stringValue ?? m["ratingKey"]?.intValue.map(String.init),
              let part = m.at("Media", 0, "Part", 0, "key")?.stringValue else { return nil }
        let albumArtist = m["grandparentTitle"]?.stringValue ?? ""
        let artist = m["originalTitle"]?.stringValue ?? albumArtist
        let dur = m["duration"]?.intValue.map { $0 / 1000 }
        let album = m["parentTitle"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        let thumb = m["thumb"]?.stringValue ?? m["parentThumb"]?.stringValue
        return LibraryItem(source: .plex, itemId: rk, title: m["title"]?.stringValue ?? "", artist: artist,
                           albumArtist: albumArtist, album: album, duration: dur,
                           codec: m.at("Media", 0, "audioCodec")?.stringValue, partKey: part,
                           thumbnail: thumb.map { "ytp-plex://" + $0 })
    }

    func rawSearch(_ query: String, limit: Int) async throws -> [LibraryItem] {
        let req = try serverRequest("/hubs/search", query: [("query", query), ("limit", String(limit)), ("includeCollections", "0")])
        let res = try await http.send(req)
        guard res.isSuccess else { throw YTPError.http(status: res.status, message: "Plex search failed (HTTP \(res.status))") }
        let v = try JSONValue.parse(res.body)
        var out: [LibraryItem] = []
        for hub in v.at("MediaContainer", "Hub")?.arrayValue ?? [] where hub["type"]?.stringValue == "track" {
            out += (hub["Metadata"]?.arrayValue ?? []).compactMap(Self.parse)
        }
        return out
    }

    func itemByID(_ itemId: String) async throws -> LibraryItem? {
        let req = try serverRequest("/library/metadata/" + percentEncode(itemId))
        let res = try await http.send(req)
        if res.status == 404 { return nil }
        guard res.isSuccess else { throw YTPError.http(status: res.status, message: "Plex answered HTTP \(res.status)") }
        let v = try JSONValue.parse(res.body)
        return v.at("MediaContainer", "Metadata", 0).flatMap(Self.parse)
    }

    // MARK: Streams

    /// Direct or transcoded URL for the budget (spec-server 8.1 with the iOS direct-play list).
    public func stream(for item: LibraryItem, budgetKbps: Int?) async throws -> LibraryStream {
        guard let (url, token) = server() else { throw YTPError.notConfigured("Connect Plex in Settings first") }
        return Self.streamURL(base: url, token: token, clientId: clientID(), item: item, budget: budgetKbps)
    }

    static func streamURL(base: String, token: String, clientId: String, item: LibraryItem, budget: Int?) -> LibraryStream {
        let codec = item.codec?.lowercased()
        let direct = codec == nil || directCodecs.contains(codec!)
        let original = codec.map { lossless.contains($0) } == true ? 1000 : 320
        if direct, budget == nil || budget! >= original, let part = item.partKey,
           let url = URL(string: "\(base)\(part)?X-Plex-Token=\(percentEncode(token))") {
            return LibraryStream(url: url, kbps: original, isTranscode: false)
        }
        let rate = StreamMath.plexBitrate(budget)
        let path = percentEncode("/library/metadata/\(item.itemId)")
        let s = "\(base)/music/:/transcode/universal/start.mp3?path=\(path)&mediaIndex=0&partIndex=0&protocol=http"
            + "&directPlay=0&directStream=0&musicBitrate=\(rate)&X-Plex-Product=\(product)&X-Plex-Platform=Chrome"
            + "&X-Plex-Client-Identifier=\(percentEncode(clientId))&X-Plex-Token=\(percentEncode(token))"
        return LibraryStream(url: URL(string: s) ?? URL(fileURLWithPath: "/"), kbps: rate, isTranscode: true)
    }
}
