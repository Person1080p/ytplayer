import Foundation
import YTPCore

/// Jellyfin: sign-in, search, matching (`source_matches`), stream URLs (spec-server 8.6).
public final class JellyfinClient: JellyfinService, MatchedLibrary, Sendable {
    public let id: LibrarySourceId = .jellyfin
    static let client = "ytp"
    static let device = "ytp ios"
    static let version = "1.0"
    static let matcherVersion = 1
    static let friendlyContainers: Set<String> = ["mp3", "m4a", "mp4", "m4b", "aac", "flac", "ogg", "oga", "opus", "webm", "wav"]
    /// iOS direct-play list (spec-playback 2.2).
    static let directCodecs: Set<String> = ["mp3", "aac", "m4a", "alac", "flac", "wav", "aiff", "pcm_s16le", "pcm_s24le"]
    static let notJellyfin = "That address doesn't look like a Jellyfin server"
    static let connectionKeys = [SettingsKey.jellyfinURL, SettingsKey.jellyfinUserId, SettingsKey.jellyfinUser, SettingsKey.jellyfinServerName]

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
        matchStore = LibraryMatchStore(db: db, source: .jellyfin, clock: clock, version: Self.matcherVersion)
    }

    var clockRef: any Clock { clock }
    var searchesRawTitle: Bool { true }
    var noLongerThereMessage: String { "That track is no longer on the Jellyfin server" }

    // MARK: Ids and parsing

    /// 32 lowercase hex characters; dashed GUIDs are accepted.
    static func normalizeItemID(_ raw: String) -> String? {
        let id = raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "-", with: "").lowercased()
        guard id.utf8.count == 32, id.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }) else { return nil }
        return id
    }
    func normalizeItemId(_ raw: String) -> String? { Self.normalizeItemID(raw) }

    static func pickCodec(container: String?, streamCodec: String?) -> String? {
        let c = container?.lowercased().nilIfEmpty
        let s = streamCodec?.lowercased().nilIfEmpty
        let friendly = c.map { $0.split(separator: ",").contains { friendlyContainers.contains($0.trimmingCharacters(in: .whitespaces)) } } ?? true
        return friendly ? (s ?? c) : c
    }

    static func parse(_ m: JSONValue) -> LibraryItem? {
        guard let rawId = m["Id"]?.stringValue, let itemId = normalizeItemID(rawId) else { return nil }
        func str(_ k: String) -> String? { m[k]?.stringValue?.trimmingCharacters(in: .whitespaces).nilIfEmpty }
        let albumArtist = str("AlbumArtist") ?? ""
        let artists = (m["Artists"]?.arrayValue ?? []).compactMap { $0.stringValue?.trimmingCharacters(in: .whitespaces).nilIfEmpty }
        let artist = artists.isEmpty ? albumArtist : artists.joined(separator: ", ")
        let source = m.at("MediaSources", 0)
        let streamCodec = (source?["MediaStreams"]?.arrayValue ?? []).first { $0["Type"]?.stringValue == "Audio" }?["Codec"]?.stringValue
        let container = source?["Container"]?.stringValue ?? m["Container"]?.stringValue
        let ticks = m["RunTimeTicks"]?.doubleValue ?? source?["RunTimeTicks"]?.doubleValue
        let dur = ticks.map { Int($0 / 10_000_000) }.flatMap { $0 > 0 ? $0 : nil }
        let hasArt = !(m.at("ImageTags", "Primary")?.stringValue ?? "").isEmpty || !(m["AlbumPrimaryImageTag"]?.stringValue ?? "").isEmpty
        return LibraryItem(source: .jellyfin, itemId: itemId, title: str("Name") ?? "", artist: artist, albumArtist: albumArtist,
                           album: str("Album"), duration: dur, codec: pickCodec(container: container, streamCodec: streamCodec),
                           thumbnail: hasArt ? "ytp-jf://" + itemId : nil)
    }

    // MARK: Connection

    func deviceID() -> String {
        if let id = settings.string(SettingsKey.jellyfinDeviceId), !id.isEmpty { return id }
        let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        settings.set(SettingsKey.jellyfinDeviceId, id)
        return id
    }

    static func authValue(deviceId: String, token: String?) -> String {
        var v = "MediaBrowser Client=\"\(client)\", Device=\"\(device)\", DeviceId=\"\(deviceId)\", Version=\"\(version)\""
        if let token { v += ", Token=\"\(token)\"" }
        return v
    }

    struct Conn { var url: String; var token: String; var userId: String }

    func conn() -> Conn? {
        guard let url = settings.string(SettingsKey.jellyfinURL), !url.isEmpty,
              let token = secrets.secret(SecretKey.jellyfinToken), !token.isEmpty else { return nil }
        return Conn(url: url, token: token, userId: settings.string(SettingsKey.jellyfinUserId) ?? "")
    }

    func isConfigured() -> Bool { conn() != nil }

    public func info() async -> JellyfinInfo {
        JellyfinInfo(connected: isConfigured(), url: settings.string(SettingsKey.jellyfinURL),
                     serverName: settings.string(SettingsKey.jellyfinServerName), user: settings.string(SettingsKey.jellyfinUser))
    }

    static func normalizeURL(_ input: String) throws -> String {
        let s = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { throw YTPError.badRequest("Enter the Jellyfin server address") }
        let full = s.contains("://") ? s : "http://" + s
        guard var comps = URLComponents(string: full), let scheme = comps.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = comps.host, !host.isEmpty else { throw YTPError.badRequest("That isn't a valid server address") }
        comps.query = nil
        comps.fragment = nil
        var out = comps.string ?? full
        while out.hasSuffix("/") { out.removeLast() }
        return out
    }

    private func authed(_ c: Conn, _ method: HTTPRequest.Method, _ path: String, query: [(String, String)] = [], timeout: Double = 8) throws -> HTTPRequest {
        let auth = Self.authValue(deviceId: deviceID(), token: c.token)
        guard let url = URLEncoding.url(c.url + path, query: query) else { throw YTPError.badRequest("bad url") }
        return HTTPRequest(method: method, url: url, headers: ["accept": "application/json", "Authorization": auth,
                                                                "X-Emby-Authorization": auth, "X-Emby-Token": c.token], timeout: timeout)
    }

    private func unreachable(_ url: String, _ error: Error) -> YTPError {
        if let u = error as? URLError, u.code == .timedOut {
            return .network("Couldn't reach a server at \(url) (it didn't answer in time)")
        }
        return .network("Couldn't reach a server at \(url)")
    }

    public func connect(url rawURL: String, username: String, password: String) async throws -> JellyfinInfo {
        let url = try Self.normalizeURL(rawURL)
        let user = username.trimmingCharacters(in: .whitespaces)
        if user.isEmpty { throw YTPError.badRequest("Enter your Jellyfin user name") }
        guard let pubURL = URL(string: url + "/System/Info/Public") else { throw YTPError.badRequest("That isn't a valid server address") }
        let pub: HTTPResponse
        do { pub = try await http.send(HTTPRequest(method: .get, url: pubURL, headers: ["accept": "application/json"], timeout: 8)) }
        catch { throw unreachable(url, error) }
        guard pub.isSuccess, let pj = try? JSONValue.parse(pub.body), pj["Id"]?.stringValue != nil else {
            throw YTPError.badRequest(Self.notJellyfin)
        }
        let serverName = pj["ServerName"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? "Jellyfin"

        let auth = Self.authValue(deviceId: deviceID(), token: nil)
        guard let authURL = URL(string: url + "/Users/AuthenticateByName") else { throw YTPError.badRequest("That isn't a valid server address") }
        let body = JSONValue.object(["Username": .string(user), "Pw": .string(password)]).encoded()
        let res: HTTPResponse
        do {
            res = try await http.send(HTTPRequest.json(.post, url: authURL, body: body,
                                                       headers: ["accept": "application/json", "Authorization": auth, "X-Emby-Authorization": auth], timeout: 8))
        } catch { throw unreachable(url, error) }
        if res.status == 401 || res.status == 403 { throw YTPError.badRequest("Wrong user name or password") }
        guard res.isSuccess else { throw YTPError.unavailable("The Jellyfin server refused the sign-in (HTTP \(res.status))") }
        guard let v = try? JSONValue.parse(res.body), let token = v["AccessToken"]?.stringValue, !token.isEmpty,
              let uid = v.at("User", "Id")?.stringValue.flatMap(Self.normalizeItemID) else { throw YTPError.badRequest(Self.notJellyfin) }
        settings.set(SettingsKey.jellyfinURL, url)
        secrets.setSecret(SecretKey.jellyfinToken, token)
        settings.set(SettingsKey.jellyfinUserId, uid)
        settings.set(SettingsKey.jellyfinUser, v.at("User", "Name")?.stringValue ?? user)
        settings.set(SettingsKey.jellyfinServerName, serverName)
        matchStore.clear()
        changes.publish(.jellyfin)
        return await info()
    }

    public func disconnect() async {
        if let c = conn(), let req = try? authed(c, .post, "/Sessions/Logout", timeout: 3) { _ = try? await http.send(req) }
        for k in Self.connectionKeys { settings.set(k, nil) }
        secrets.setSecret(SecretKey.jellyfinToken, nil)
        matchStore.clear()
        changes.publish(.jellyfin)
    }

    // MARK: Items

    private func items(_ query: [(String, String)]) async throws -> [LibraryItem] {
        guard let c = conn() else { throw YTPError.notConfigured("Jellyfin isn't connected") }
        let q: [(String, String)] = [("IncludeItemTypes", "Audio"), ("Recursive", "true"), ("Fields", "MediaSources,Path")] + query
        var res = try await http.send(try authed(c, .get, "/Items", query: q + [("userId", c.userId)]))
        if res.status == 404 {
            res = try await http.send(try authed(c, .get, "/Users/\(c.userId)/Items", query: q))
        }
        if res.status == 401 { throw YTPError.unavailable("Jellyfin sign-in expired: sign in again in Settings") }
        guard res.isSuccess else { throw YTPError.http(status: res.status, message: "Jellyfin answered HTTP \(res.status)") }
        let v = try JSONValue.parse(res.body)
        return (v["Items"]?.arrayValue ?? []).compactMap(Self.parse)
    }

    func rawSearch(_ query: String, limit: Int) async throws -> [LibraryItem] {
        let q = query.trimmingCharacters(in: .whitespaces)
        if q.isEmpty { return [] }
        return try await items([("searchTerm", q), ("Limit", String(limit))])
    }

    func itemByID(_ itemId: String) async throws -> LibraryItem? {
        guard let id = Self.normalizeItemID(itemId) else { return nil }
        return try await items([("Ids", id)]).first
    }

    // MARK: Streams

    static func lossless(_ codec: String?) -> Bool {
        guard let c = codec else { return false }
        return ["flac", "alac", "wav", "ape", "wv", "wavpack", "aiff"].contains(c) || c.hasPrefix("pcm") || c.hasPrefix("dsd")
    }

    static func buildStreamURL(base: String, token: String, deviceId: String, itemId: String, codec: String?, budget: Int?) -> LibraryStream {
        let codec = codec?.lowercased()
        let original = lossless(codec) ? 1000 : 320
        let t = percentEncode(token)
        if codec == nil || directCodecs.contains(codec!), budget == nil || budget! >= original,
           let url = URL(string: "\(base)/Audio/\(itemId)/stream?static=true&api_key=\(t)") {
            return LibraryStream(url: url, kbps: original, isTranscode: false)
        }
        let rate = StreamMath.plexBitrate(budget)
        let s = "\(base)/Audio/\(itemId)/stream.mp3?audioCodec=mp3&audioBitRate=\(rate * 1000)&deviceId=\(percentEncode(deviceId))&api_key=\(t)"
        return LibraryStream(url: URL(string: s) ?? URL(fileURLWithPath: "/"), kbps: rate, isTranscode: true)
    }

    public func stream(for item: LibraryItem, budgetKbps: Int?) async throws -> LibraryStream {
        guard let c = conn() else { throw YTPError.notConfigured("Jellyfin isn't connected") }
        return Self.buildStreamURL(base: c.url, token: c.token, deviceId: deviceID(), itemId: item.itemId, codec: item.codec, budget: budgetKbps)
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
