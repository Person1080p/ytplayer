#if os(iOS)
import Foundation
import Observation
import UIKit
import YTPCore
import YTPData

/// Client for `/api/social/rooms` (Listening Rooms / Jam) and `/api/social/playlists` + `/api/social/blend`
/// (Collaborative Playlists & Shared Blends), with an automatic local preview fallback when no server is configured.
@MainActor
@Observable
final class SocialService {
    static let shared = SocialService()

    private static let displayNameKey = "ytp.social.displayName"

    var displayName: String {
        didSet {
            let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                UserDefaults.standard.set(trimmed, forKey: Self.displayNameKey)
            }
        }
    }

    private(set) var rooms: [ListeningRoom] = []
    private(set) var activeRoom: ListeningRoom?
    private(set) var isHostingRoom = false

    private(set) var playlists: [CollaborativePlaylist] = []
    var selectedPlaylist: CollaborativePlaylist?

    private(set) var isLoading = false
    private(set) var errorMessage: String?
    private(set) var usingOfflinePreview = false

    @ObservationIgnored private var roomEventsTask: Task<Void, Never>?
    @ObservationIgnored private var hostSyncTask: Task<Void, Never>?
    @ObservationIgnored private var activeBaseURL: String?

    init() {
        let saved = UserDefaults.standard.string(forKey: Self.displayNameKey)
        self.displayName = (saved?.isEmpty == false) ? saved! : UIDevice.current.name
    }

    var isServerConfigured: Bool { !serverSettings().urls.isEmpty }

    private var effectiveName: String {
        let clean = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty ? UIDevice.current.name : clean
    }

    private func serverSettings() -> ServerSettings {
        let env = AppEnvironment.shared
        return ServerSettings(settings: env.store.settings, secrets: env.secrets)
    }

    // MARK: - HTTP Helper

    private func candidateBases() -> [String] {
        var urls = serverSettings().urls
        if let active = activeBaseURL, let idx = urls.firstIndex(of: active), idx > 0 {
            urls.remove(at: idx)
            urls.insert(active, at: 0)
        }
        return urls
    }

    private func makeRequest(base: String, path: String, method: String = "GET", body: Data? = nil, timeout: TimeInterval = 10) -> URLRequest? {
        guard let url = URL(string: base + "/api" + path) else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = timeout
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token = serverSettings().token {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return req
    }

    private func requestJSON<T: Decodable>(_ type: T.Type, path: String, method: String = "GET", body: Data? = nil) async throws -> T {
        let bases = candidateBases()
        guard !bases.isEmpty else { throw URLError(.badURL) }
        var lastErr: Error = URLError(.cannotConnectToHost)
        for base in bases {
            guard let req = makeRequest(base: base, path: path, method: method, body: body) else { continue }
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                if let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                    activeBaseURL = base
                    usingOfflinePreview = false
                    return try JSONDecoder().decode(type, from: data)
                }
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                let msg = (try? JSONDecoder().decode(ServerErrorBody.self, from: data))?.error ?? "HTTP \(code)"
                lastErr = NSError(domain: "YTPSocial", code: code, userInfo: [NSLocalizedDescriptionKey: msg])
                if code == 400 || code == 404 || code == 401 { throw lastErr }
            } catch {
                if error is CancellationError { throw error }
                lastErr = error
            }
        }
        throw lastErr
    }

    // MARK: - Listening Rooms (Jam)

    func loadRooms() async {
        guard isServerConfigured else {
            usingOfflinePreview = true
            return
        }
        isLoading = true
        defer { isLoading = false }
        do {
            rooms = try await requestJSON([ListeningRoom].self, path: "/social/rooms")
            errorMessage = nil
        } catch is CancellationError {
            return
        } catch {
            usingOfflinePreview = true
            errorMessage = error.localizedDescription
        }
    }

    @discardableResult
    func createRoom(name: String, player: PlayerEngine) async -> ListeningRoom? {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let roomName = title.isEmpty ? "\(effectiveName)'s Jam" : title
        let currentTrack = player.queue.current?.track
        let queueTracks = Array(player.queue.items.map(\.track).prefix(40))

        guard isServerConfigured else {
            usingOfflinePreview = true
            let local = ListeningRoom(
                id: UUID().uuidString,
                code: Self.localCode(),
                name: roomName,
                hostName: effectiveName,
                participants: [effectiveName],
                track: currentTrack,
                position: player.snapshot.position,
                isPlaying: player.snapshot.playing,
                queue: queueTracks,
                updatedAt: Int(Date().timeIntervalSince1970)
            )
            rooms.insert(local, at: 0)
            enterRoom(local, hosting: true)
            return local
        }

        isLoading = true
        defer { isLoading = false }
        let body = CreateRoomPayload(
            name: roomName,
            hostName: effectiveName,
            track: currentTrack,
            position: player.snapshot.position,
            isPlaying: player.snapshot.playing,
            queue: queueTracks
        )
        do {
            let encoded = try JSONEncoder().encode(body)
            let room = try await requestJSON(ListeningRoom.self, path: "/social/rooms", method: "POST", body: encoded)
            upsertRoom(room)
            enterRoom(room, hosting: true)
            errorMessage = nil
            return room
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    @discardableResult
    func joinRoom(code rawCode: String) async -> ListeningRoom? {
        let code = rawCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !code.isEmpty else { return nil }

        if !isServerConfigured {
            if var local = rooms.first(where: { $0.code.caseInsensitiveCompare(code) == .orderedSame }) {
                if !local.participants.contains(where: { $0.caseInsensitiveCompare(effectiveName) == .orderedSame }) {
                    local.participants.append(effectiveName)
                }
                upsertRoom(local)
                enterRoom(local, hosting: local.hostName.caseInsensitiveCompare(effectiveName) == .orderedSame)
                return local
            }
            errorMessage = "Configure a YTP server in Settings to join friends' Jam codes."
            return nil
        }

        isLoading = true
        defer { isLoading = false }
        do {
            let encoded = try JSONEncoder().encode(JoinRoomPayload(displayName: effectiveName))
            let room = try await requestJSON(ListeningRoom.self, path: "/social/rooms/\(code)/join", method: "POST", body: encoded)
            upsertRoom(room)
            let hosting = room.hostName.caseInsensitiveCompare(effectiveName) == .orderedSame
            enterRoom(room, hosting: hosting)
            await applyRemoteRoomState(room, forcePlay: true)
            errorMessage = nil
            return room
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    func leaveRoom() {
        roomEventsTask?.cancel()
        roomEventsTask = nil
        hostSyncTask?.cancel()
        hostSyncTask = nil
        activeRoom = nil
        isHostingRoom = false
    }

    func syncHostState(from player: PlayerEngine) async {
        guard var room = activeRoom else { return }
        let track = player.queue.current?.track
        let queueTracks = Array(player.queue.items.map(\.track).prefix(40))

        if !isServerConfigured || usingOfflinePreview {
            room.track = track
            room.position = player.snapshot.position
            room.isPlaying = player.snapshot.playing
            room.queue = queueTracks
            room.updatedAt = Int(Date().timeIntervalSince1970)
            activeRoom = room
            upsertRoom(room)
            return
        }

        let payload = SyncRoomPayload(
            track: track,
            position: player.snapshot.position,
            isPlaying: player.snapshot.playing,
            queue: queueTracks,
            addTrack: nil,
            addedBy: effectiveName
        )
        guard let body = try? JSONEncoder().encode(payload) else { return }
        if let updated = try? await requestJSON(ListeningRoom.self, path: "/social/rooms/\(room.code)/sync", method: "POST", body: body) {
            activeRoom = updated
            upsertRoom(updated)
        }
    }

    func addTrackToRoom(_ track: Track) async {
        guard var room = activeRoom else { return }
        if !isServerConfigured || usingOfflinePreview {
            if room.track == nil { room.track = track }
            room.queue.append(track)
            room.updatedAt = Int(Date().timeIntervalSince1970)
            activeRoom = room
            upsertRoom(room)
            AppEnvironment.shared.model.showToast("Added to Jam queue")
            return
        }

        let payload = SyncRoomPayload(
            track: nil,
            position: nil,
            isPlaying: nil,
            queue: nil,
            addTrack: track,
            addedBy: effectiveName
        )
        guard let body = try? JSONEncoder().encode(payload) else { return }
        do {
            let updated = try await requestJSON(ListeningRoom.self, path: "/social/rooms/\(room.code)/sync", method: "POST", body: body)
            activeRoom = updated
            upsertRoom(updated)
            AppEnvironment.shared.model.showToast("Added to Jam queue")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func enterRoom(_ room: ListeningRoom, hosting: Bool) {
        leaveRoom()
        activeRoom = room
        isHostingRoom = hosting

        if hosting {
            hostSyncTask = Task { [weak self] in
                guard let self else { return }
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(5))
                    guard !Task.isCancelled else { break }
                    await self.syncHostState(from: AppEnvironment.shared.player)
                }
            }
        }

        guard isServerConfigured && !usingOfflinePreview else { return }
        let code = room.code
        roomEventsTask = Task { [weak self] in
            guard let self else { return }
            await self.streamRoomEvents(code: code)
        }
    }

    private func streamRoomEvents(code: String) async {
        while !Task.isCancelled {
            guard let base = candidateBases().first,
                  let req = makeRequest(base: base, path: "/social/rooms/\(code)/events", timeout: 3600) else {
                try? await Task.sleep(for: .seconds(4))
                continue
            }
            var sseReq = req
            sseReq.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            do {
                let (bytes, resp) = try await URLSession.shared.bytes(for: sseReq)
                guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                    try? await Task.sleep(for: .seconds(4))
                    continue
                }
                for try await line in bytes.lines {
                    if Task.isCancelled { break }
                    guard line.hasPrefix("data:") else { continue }
                    let raw = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                    guard let data = raw.data(using: .utf8),
                          let ev = try? JSONDecoder().decode(RoomEventEnvelope.self, from: data),
                          let room = ev.room else { continue }
                    activeRoom = room
                    upsertRoom(room)
                    if !isHostingRoom {
                        await applyRemoteRoomState(room, forcePlay: false)
                    }
                }
            } catch is CancellationError {
                break
            } catch {
                try? await Task.sleep(for: .seconds(4))
            }
        }
    }

    private func applyRemoteRoomState(_ room: ListeningRoom, forcePlay: Bool) async {
        guard !isHostingRoom else { return }
        let player = AppEnvironment.shared.player
        guard let target = room.track else { return }

        if player.queue.current?.track.videoId != target.videoId {
            let tracks = room.queue.contains(where: { $0.videoId == target.videoId }) ? room.queue : [target] + room.queue
            let idx = tracks.firstIndex(where: { $0.videoId == target.videoId }) ?? 0
            await player.play(tracks: tracks, startingAt: idx)
            if room.position > 1 {
                try? await Task.sleep(for: .milliseconds(500))
                player.seek(to: room.position)
            }
            if !room.isPlaying && !forcePlay {
                player.pause(from: "jam")
            }
            return
        }

        if room.isPlaying && !player.snapshot.playing {
            player.play(from: "jam")
        } else if !room.isPlaying && player.snapshot.playing {
            player.pause(from: "jam")
        }

        if abs(player.snapshot.position - room.position) > 3.0 {
            player.seek(to: room.position)
        }
    }

    private func upsertRoom(_ room: ListeningRoom) {
        if let idx = rooms.firstIndex(where: { $0.code == room.code }) {
            rooms[idx] = room
        } else {
            rooms.insert(room, at: 0)
        }
    }

    // MARK: - Collaborative Playlists & Shared Blends

    func loadPlaylists() async {
        guard isServerConfigured else {
            usingOfflinePreview = true
            return
        }
        isLoading = true
        defer { isLoading = false }
        do {
            playlists = try await requestJSON([CollaborativePlaylist].self, path: "/social/playlists")
            if let current = selectedPlaylist,
               let refreshed = playlists.first(where: { $0.code == current.code }) {
                selectedPlaylist = refreshed
            }
            errorMessage = nil
        } catch is CancellationError {
            return
        } catch {
            usingOfflinePreview = true
            errorMessage = error.localizedDescription
        }
    }

    @discardableResult
    func createPlaylist(name: String, description: String? = nil, initialTracks: [Track] = []) async -> CollaborativePlaylist? {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else { return nil }
        let ts = Int(Date().timeIntervalSince1970)

        if !isServerConfigured || usingOfflinePreview {
            usingOfflinePreview = true
            let items = initialTracks.map {
                CollaborativeTrack(id: UUID().uuidString, track: $0, addedBy: effectiveName, addedAt: ts)
            }
            let pl = CollaborativePlaylist(
                id: UUID().uuidString,
                code: Self.localCode(),
                name: cleanName,
                description: description,
                contributors: [effectiveName],
                tracks: items,
                updatedAt: ts
            )
            upsertPlaylist(pl)
            selectedPlaylist = pl
            return pl
        }

        isLoading = true
        defer { isLoading = false }
        let body = CreateCollabPlaylistPayload(
            name: cleanName,
            description: description,
            createdBy: effectiveName,
            tracks: initialTracks
        )
        do {
            let encoded = try JSONEncoder().encode(body)
            let pl = try await requestJSON(CollaborativePlaylist.self, path: "/social/playlists", method: "POST", body: encoded)
            upsertPlaylist(pl)
            selectedPlaylist = pl
            errorMessage = nil
            return pl
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    @discardableResult
    func joinPlaylist(code rawCode: String) async -> CollaborativePlaylist? {
        let code = rawCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !code.isEmpty else { return nil }

        if !isServerConfigured {
            if let local = playlists.first(where: { $0.code.caseInsensitiveCompare(code) == .orderedSame }) {
                selectedPlaylist = local
                return local
            }
            errorMessage = "Configure a YTP server in Settings to open shared playlist codes."
            return nil
        }

        isLoading = true
        defer { isLoading = false }
        do {
            let pl = try await requestJSON(CollaborativePlaylist.self, path: "/social/playlists/\(code)")
            upsertPlaylist(pl)
            selectedPlaylist = pl
            errorMessage = nil
            return pl
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    func addTrack(_ track: Track, to code: String) async {
        let code = code.uppercased()
        let ts = Int(Date().timeIntervalSince1970)
        if !isServerConfigured || usingOfflinePreview {
            guard var pl = playlists.first(where: { $0.code == code }) else { return }
            if !pl.contributors.contains(where: { $0.caseInsensitiveCompare(effectiveName) == .orderedSame }) {
                pl.contributors.append(effectiveName)
            }
            pl.tracks.append(CollaborativeTrack(id: UUID().uuidString, track: track, addedBy: effectiveName, addedAt: ts))
            pl.updatedAt = ts
            upsertPlaylist(pl)
            if selectedPlaylist?.code == code { selectedPlaylist = pl }
            AppEnvironment.shared.model.showToast("Added to \(pl.name)")
            return
        }

        do {
            let encoded = try JSONEncoder().encode(AddCollabTrackPayload(track: track, addedBy: effectiveName))
            let pl = try await requestJSON(CollaborativePlaylist.self, path: "/social/playlists/\(code)/tracks", method: "POST", body: encoded)
            upsertPlaylist(pl)
            if selectedPlaylist?.code == code { selectedPlaylist = pl }
            AppEnvironment.shared.model.showToast("Added to \(pl.name)")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func removeTrack(id trackId: String, from code: String) async {
        let code = code.uppercased()
        if !isServerConfigured || usingOfflinePreview {
            guard var pl = playlists.first(where: { $0.code == code }) else { return }
            pl.tracks.removeAll { $0.id == trackId || $0.track.videoId == trackId }
            pl.updatedAt = Int(Date().timeIntervalSince1970)
            upsertPlaylist(pl)
            if selectedPlaylist?.code == code { selectedPlaylist = pl }
            return
        }

        do {
            let pl = try await requestJSON(CollaborativePlaylist.self, path: "/social/playlists/\(code)/tracks/\(trackId)", method: "DELETE")
            upsertPlaylist(pl)
            if selectedPlaylist?.code == code { selectedPlaylist = pl }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    @discardableResult
    func createBlend(name: String? = nil, myTracks: [Track], friendName: String, friendTracks: [Track]) async -> CollaborativePlaylist? {
        let friend = friendName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Friend" : friendName.trimmingCharacters(in: .whitespacesAndNewlines)
        let blendName = (name?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "\(effectiveName) + \(friend) Blend"
        let ts = Int(Date().timeIntervalSince1970)

        if !isServerConfigured || usingOfflinePreview {
            usingOfflinePreview = true
            var seen = Set<String>()
            var interleaved: [CollaborativeTrack] = []
            let count = max(myTracks.count, friendTracks.count)
            for i in 0..<count {
                if i < myTracks.count, seen.insert(myTracks[i].videoId).inserted {
                    interleaved.append(CollaborativeTrack(id: UUID().uuidString, track: myTracks[i], addedBy: effectiveName, addedAt: ts))
                }
                if i < friendTracks.count, seen.insert(friendTracks[i].videoId).inserted {
                    interleaved.append(CollaborativeTrack(id: UUID().uuidString, track: friendTracks[i], addedBy: friend, addedAt: ts))
                }
            }
            let pl = CollaborativePlaylist(
                id: UUID().uuidString,
                code: Self.localCode(),
                name: blendName,
                description: "Shared Blend featuring \(effectiveName) & \(friend)",
                contributors: [effectiveName, friend],
                tracks: interleaved,
                updatedAt: ts
            )
            upsertPlaylist(pl)
            selectedPlaylist = pl
            return pl
        }

        isLoading = true
        defer { isLoading = false }
        let payload = CreateBlendPayload(
            name: blendName,
            contributors: [
                BlendContributorPayload(name: effectiveName, tracks: myTracks),
                BlendContributorPayload(name: friend, tracks: friendTracks),
            ]
        )
        do {
            let encoded = try JSONEncoder().encode(payload)
            let pl = try await requestJSON(CollaborativePlaylist.self, path: "/social/blend", method: "POST", body: encoded)
            upsertPlaylist(pl)
            selectedPlaylist = pl
            errorMessage = nil
            return pl
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    private func upsertPlaylist(_ pl: CollaborativePlaylist) {
        if let idx = playlists.firstIndex(where: { $0.code == pl.code }) {
            playlists[idx] = pl
        } else {
            playlists.insert(pl, at: 0)
        }
    }

    private static func localCode() -> String {
        let chars = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        return String((0..<6).compactMap { _ in chars.randomElement() })
    }
}

// MARK: - Wire Payloads

private struct ServerErrorBody: Decodable { let error: String? }

private struct CreateRoomPayload: Encodable {
    let name: String
    let hostName: String
    let track: Track?
    let position: Double
    let isPlaying: Bool
    let queue: [Track]
}

private struct JoinRoomPayload: Encodable {
    let displayName: String
}

private struct SyncRoomPayload: Encodable {
    let track: Track?
    let position: Double?
    let isPlaying: Bool?
    let queue: [Track]?
    let addTrack: Track?
    let addedBy: String?
}

private struct RoomEventEnvelope: Decodable {
    let type: String?
    let room: ListeningRoom?
}

private struct CreateCollabPlaylistPayload: Encodable {
    let name: String
    let description: String?
    let createdBy: String
    let tracks: [Track]
}

private struct AddCollabTrackPayload: Encodable {
    let track: Track
    let addedBy: String
}

private struct BlendContributorPayload: Encodable {
    let name: String
    let tracks: [Track]
}

private struct CreateBlendPayload: Encodable {
    let name: String
    let contributors: [BlendContributorPayload]
}
#endif
