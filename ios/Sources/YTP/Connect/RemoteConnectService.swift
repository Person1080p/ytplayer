#if os(iOS)
import Foundation
import Observation
import UIKit
import YTPCore
import YTPData

/// Live Spotify Connect–style remote handoff client for iOS/iPadOS.
/// Sends periodic heartbeats to `/api/connect/state`, listens to `/api/connect/events` (SSE)
/// with polling fallback, and executes remote control + playback transfer commands.
@MainActor
@Observable
final class RemoteConnectService {
    static let shared = RemoteConnectService()

    private(set) var devices: [RemoteDeviceState] = []
    private(set) var isConnected = false
    private(set) var isLoading = false
    private(set) var lastError: String?

    @ObservationIgnored private var heartbeatTask: Task<Void, Never>?
    @ObservationIgnored private var eventsTask: Task<Void, Never>?
    @ObservationIgnored private var handledCommands: Set<String> = []
    @ObservationIgnored private var handledOrder: [String] = []
    @ObservationIgnored private var pendingTransferDeviceId: String?
    @ObservationIgnored private var activeBaseURL: String?

    var localDeviceName: String { UIDevice.current.name }
    var localPlatform: String { UIDevice.current.userInterfaceIdiom == .pad ? "ipados" : "ios" }

    var localDeviceId: String {
        let settings = serverSettings()
        return settings.deviceId(random: SystemRandom())
    }

    var isConfigured: Bool { !serverSettings().urls.isEmpty }

    /// Connected devices other than this device.
    var otherDevices: [RemoteDeviceState] {
        let me = localDeviceId
        return devices.filter { $0.deviceId != me }
    }

    private func serverSettings() -> ServerSettings {
        let env = AppEnvironment.shared
        return ServerSettings(settings: env.store.settings, secrets: env.secrets)
    }

    // MARK: - Lifecycle

    func start() {
        guard isConfigured else { return }
        if heartbeatTask == nil {
            heartbeatTask = Task { [weak self] in
                guard let self else { return }
                while !Task.isCancelled {
                    await self.pushStateNow()
                    await self.pollCommands()
                    try? await Task.sleep(for: .seconds(10))
                }
            }
        }
        if eventsTask == nil {
            eventsTask = Task { [weak self] in
                guard let self else { return }
                await self.runEventLoop()
            }
        }
    }

    func stop() {
        heartbeatTask?.cancel()
        heartbeatTask = nil
        eventsTask?.cancel()
        eventsTask = nil
        isConnected = false
    }

    // MARK: - Networking

    private func candidateBases() -> [String] {
        var urls = serverSettings().urls
        if let active = activeBaseURL, let idx = urls.firstIndex(of: active), idx > 0 {
            urls.remove(at: idx)
            urls.insert(active, at: 0)
        }
        return urls
    }

    private func makeRequest(base: String, path: String, method: String = "GET", body: Data? = nil, timeout: TimeInterval = 8) -> URLRequest? {
        guard let url = URL(string: base + "/api" + path) else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = timeout
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue(localDeviceId, forHTTPHeaderField: "X-YTP-Device")
        if let token = serverSettings().token {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return req
    }

    private func perform(path: String, method: String = "GET", body: Data? = nil, timeout: TimeInterval = 8) async throws -> Data {
        let bases = candidateBases()
        guard !bases.isEmpty else { throw URLError(.badURL) }
        var lastErr: Error = URLError(.cannotConnectToHost)
        for base in bases {
            guard let req = makeRequest(base: base, path: path, method: method, body: body, timeout: timeout) else { continue }
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                if let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                    activeBaseURL = base
                    isConnected = true
                    lastError = nil
                    return data
                }
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                lastErr = NSError(domain: "YTPConnect", code: code, userInfo: [NSLocalizedDescriptionKey: "Server returned HTTP \(code)"])
            } catch {
                if error is CancellationError { throw error }
                lastErr = error
            }
        }
        isConnected = false
        throw lastErr
    }

    // MARK: - Queue Windowing

    /// Slices at most `limit` tracks centered around `index` and returns the adjusted index within the slice,
    /// so transferring or syncing a queue with >100 tracks never clamps `index >= 100` to 99.
    static func windowTracks(_ tracks: [Track], around index: Int, limit: Int = 100) -> (tracks: [Track], index: Int) {
        guard !tracks.isEmpty else { return ([], 0) }
        let clamped = max(0, min(index, tracks.count - 1))
        guard tracks.count > limit else { return (tracks, clamped) }
        let half = limit / 2
        let start = max(0, min(clamped - half, tracks.count - limit))
        let end = min(tracks.count, start + limit)
        return (Array(tracks[start..<end]), clamped - start)
    }

    // MARK: - Heartbeat & Discovery

    func pushStateNow() async {
        guard isConfigured else { return }
        let player = AppEnvironment.shared.player
        let snap = player.snapshot
        let tracks = player.queue.items.map(\.track)
        let windowed = Self.windowTracks(tracks, around: player.queue.index)
        let payload = DeviceStatePayload(
            deviceId: localDeviceId,
            name: localDeviceName,
            platform: localPlatform,
            isPlaying: snap.playing,
            track: player.queue.current?.track,
            position: snap.position,
            duration: snap.duration,
            queueCount: tracks.count,
            isActive: snap.playing,
            tracks: windowed.tracks,
            index: windowed.index
        )
        guard let body = try? JSONEncoder().encode(payload) else { return }
        _ = try? await perform(path: "/connect/state", method: "POST", body: body, timeout: 6)
    }

    func refreshDevices() async {
        guard isConfigured else {
            devices = []
            isConnected = false
            return
        }
        isLoading = true
        defer { isLoading = false }
        await pushStateNow()
        do {
            let data = try await perform(path: "/connect/devices", timeout: 8)
            devices = try JSONDecoder().decode([RemoteDeviceState].self, from: data)
            lastError = nil
        } catch is CancellationError {
            return
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func pollCommands() async {
        guard isConfigured else { return }
        let encodedId = localDeviceId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? localDeviceId
        guard let data = try? await perform(path: "/connect/commands?deviceId=\(encodedId)", timeout: 6),
              let cmds = try? JSONDecoder().decode([IncomingCommand].self, from: data) else { return }
        for cmd in cmds {
            await handleIncoming(cmd)
        }
    }

    // MARK: - SSE Event Stream

    private func runEventLoop() async {
        var backoff: UInt64 = 2
        while !Task.isCancelled {
            guard let base = candidateBases().first,
                  let req = makeRequest(base: base, path: "/connect/events", timeout: 3600) else {
                try? await Task.sleep(for: .seconds(5))
                continue
            }
            var sseReq = req
            sseReq.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            do {
                let (bytes, resp) = try await URLSession.shared.bytes(for: sseReq)
                guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                    isConnected = false
                    try? await Task.sleep(for: .seconds(backoff))
                    backoff = min(30, backoff * 2)
                    continue
                }
                activeBaseURL = base
                isConnected = true
                backoff = 2
                for try await line in bytes.lines {
                    if Task.isCancelled { break }
                    guard line.hasPrefix("data:") else { continue }
                    let json = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                    guard let data = json.data(using: .utf8) else { continue }
                    await processEventData(data)
                }
            } catch is CancellationError {
                break
            } catch {
                isConnected = false
            }
            try? await Task.sleep(for: .seconds(backoff))
            backoff = min(30, backoff * 2)
        }
    }

    private func processEventData(_ data: Data) async {
        guard let envelope = try? JSONDecoder().decode(ConnectEventEnvelope.self, from: data) else { return }
        switch envelope.type {
        case "devices":
            if let list = envelope.devices {
                devices = list
                isConnected = true
            }
        case "command":
            if let cmd = envelope.command {
                await handleIncoming(cmd)
            }
        default:
            break
        }
    }

    // MARK: - Remote Commands & Handoff

    @discardableResult
    func sendCommand(to targetDeviceId: String, command: String, position: Double? = nil,
                     tracks: [Track]? = nil, index: Int? = nil, autoPlay: Bool? = nil) async -> Bool {
        let payload = OutgoingCommandPayload(
            targetDeviceId: targetDeviceId,
            fromDeviceId: localDeviceId,
            command: command,
            position: position,
            tracks: tracks,
            index: index,
            autoPlay: autoPlay
        )
        guard let body = try? JSONEncoder().encode(payload) else { return false }
        do {
            _ = try await perform(path: "/connect/command", method: "POST", body: body, timeout: 8)
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    /// Push this device's current queue & playback position to another device and pause locally.
    func handOffPlayback(to device: RemoteDeviceState) async {
        let env = AppEnvironment.shared
        let player = env.player
        let tracks = player.queue.items.map(\.track)
        guard !tracks.isEmpty else {
            env.model.showToast("Nothing playing to hand off")
            return
        }
        let windowed = Self.windowTracks(tracks, around: player.queue.index)
        let ok = await sendCommand(
            to: device.deviceId,
            command: "transfer",
            position: player.snapshot.position,
            tracks: windowed.tracks,
            index: windowed.index,
            autoPlay: true
        )
        if ok {
            player.pause(from: "connect")
            await pushStateNow()
            env.model.showToast("Handed off to \(device.name)")
        } else {
            env.model.showToast("Could not reach \(device.name)")
        }
    }

    /// Pull playback from a remote device onto this iPhone / iPad and resume right where it left off.
    func transferPlaybackHere(from device: RemoteDeviceState) async {
        let env = AppEnvironment.shared
        pendingTransferDeviceId = device.deviceId
        _ = await sendCommand(to: device.deviceId, command: "requestTransfer")

        // Give the remote device a moment to push its full queue via `transfer`.
        try? await Task.sleep(for: .milliseconds(1200))

        // If the remote device didn't push a full queue back, resume its known track immediately.
        if pendingTransferDeviceId == device.deviceId, let track = device.track {
            pendingTransferDeviceId = nil
            await env.player.play(tracks: [track], startingAt: 0)
            if device.position > 1 {
                try? await Task.sleep(for: .milliseconds(500))
                env.player.seek(to: device.position)
            }
            _ = await sendCommand(to: device.deviceId, command: "pause")
            await pushStateNow()
            env.model.showToast("Transferred from \(device.name)")
        }
    }

    private func handleIncoming(_ cmd: IncomingCommand) async {
        guard cmd.targetDeviceId == localDeviceId else { return }
        guard handledCommands.insert(cmd.id).inserted else { return }
        handledOrder.append(cmd.id)
        if handledOrder.count > 64 {
            let old = handledOrder.removeFirst()
            handledCommands.remove(old)
        }

        let env = AppEnvironment.shared
        let player = env.player
        switch cmd.command {
        case "play":
            player.play(from: "connect")
        case "pause":
            player.pause(from: "connect")
        case "next":
            player.next()
        case "previous":
            player.previous()
        case "seek":
            if let pos = cmd.position { player.seek(to: pos) }
        case "transfer":
            pendingTransferDeviceId = nil
            if let tracks = cmd.tracks, !tracks.isEmpty {
                let idx = min(max(0, cmd.index ?? 0), tracks.count - 1)
                await player.play(tracks: tracks, startingAt: idx)
                if let pos = cmd.position, pos > 1 {
                    try? await Task.sleep(for: .milliseconds(500))
                    player.seek(to: pos)
                }
                if cmd.autoPlay == false {
                    player.pause(from: "connect")
                }
                env.model.showToast("Playback transferred here")
            }
        case "requestTransfer":
            if let from = cmd.fromDeviceId {
                let tracks = player.queue.items.map(\.track)
                if !tracks.isEmpty {
                    let windowed = Self.windowTracks(tracks, around: player.queue.index)
                    let ok = await sendCommand(
                        to: from,
                        command: "transfer",
                        position: player.snapshot.position,
                        tracks: windowed.tracks,
                        index: windowed.index,
                        autoPlay: true
                    )
                    if ok { player.pause(from: "connect") }
                }
            }
        default:
            break
        }
        await pushStateNow()
    }
}

// MARK: - Wire Payloads

private struct DeviceStatePayload: Encodable {
    let deviceId: String
    let name: String
    let platform: String
    let isPlaying: Bool
    let track: Track?
    let position: Double
    let duration: Double
    let queueCount: Int
    let isActive: Bool
    let tracks: [Track]
    let index: Int
}

private struct OutgoingCommandPayload: Encodable {
    let targetDeviceId: String
    let fromDeviceId: String
    let command: String
    let position: Double?
    let tracks: [Track]?
    let index: Int?
    let autoPlay: Bool?
}

private struct IncomingCommand: Decodable {
    let id: String
    let targetDeviceId: String
    let fromDeviceId: String?
    let command: String
    let position: Double?
    let tracks: [Track]?
    let index: Int?
    let autoPlay: Bool?
}

private struct ConnectEventEnvelope: Decodable {
    let type: String
    let devices: [RemoteDeviceState]?
    let command: IncomingCommand?
}
#endif
