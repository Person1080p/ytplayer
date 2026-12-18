#if os(watchOS)
import Foundation
import Observation
import SwiftUI
#if canImport(WatchConnectivity)
import WatchConnectivity
#endif

/// Dedicated watchOS SwiftUI companion app with Now Playing remote controls, Digital Crown volume,
/// Play/Pause/Next/Previous, Like toggle, and Quick Queue synced over `WatchConnectivity`.
@main
struct YTPWatchApp: App {
    @State private var session = WatchSessionManager()

    var body: some Scene {
        WindowGroup {
            WatchRootView(session: session)
        }
    }
}

struct WatchQueueEntry: Identifiable, Hashable {
    let index: Int
    let videoId: String
    let title: String
    let artist: String
    let isCurrent: Bool
    var id: String { "\(index)-\(videoId)" }
}

@MainActor
@Observable
final class WatchSessionManager: NSObject {
    var title: String = "Not Playing"
    var artist: String = "Open YTP on iPhone"
    var isPlaying: Bool = false
    var isLiked: Bool = false
    var position: Double = 0
    var duration: Double = 0
    var artworkData: Data?
    var queue: [WatchQueueEntry] = []
    var isReachable: Bool = false
    var volume: Double = 0.7

    override init() {
        super.init()
        activate()
    }

    func activate() {
        #if canImport(WatchConnectivity)
        guard WCSession.isSupported() else { return }
        let s = WCSession.default
        s.delegate = self
        s.activate()
        isReachable = s.isReachable
        apply(payload: s.receivedApplicationContext)
        #endif
    }

    func sendCommand(_ command: String, extra: [String: Any] = [:]) {
        var msg: [String: Any] = ["command": command]
        for (k, v) in extra { msg[k] = v }

        #if canImport(WatchConnectivity)
        let s = WCSession.default
        guard s.activationState == .activated else { return }
        if s.isReachable {
            s.sendMessage(msg, replyHandler: { [weak self] reply in
                nonisolated(unsafe) let copy = reply
                Task { @MainActor [weak self] in
                    self?.apply(payload: copy)
                }
            }, errorHandler: nil)
        } else {
            s.transferUserInfo(msg)
        }
        #endif
    }

    func togglePlayPause() {
        isPlaying.toggle()
        sendCommand("toggle")
    }

    func nextTrack() { sendCommand("next") }
    func previousTrack() { sendCommand("previous") }

    func toggleLike() {
        isLiked.toggle()
        sendCommand("like", extra: ["liked": isLiked])
    }

    func jump(to index: Int) {
        sendCommand("jump", extra: ["index": index])
    }

    func requestSync() {
        sendCommand("sync")
    }

    private func apply(payload: [String: Any]) {
        guard !payload.isEmpty else { return }
        if let t = payload["title"] as? String { title = t }
        if let a = payload["artist"] as? String { artist = a }
        if let p = payload["isPlaying"] as? Bool { isPlaying = p }
        if let l = payload["isLiked"] as? Bool { isLiked = l }
        if let pos = payload["position"] as? Double { position = pos }
        if let dur = payload["duration"] as? Double { duration = dur }
        if let art = payload["artwork"] as? Data { artworkData = art }
        if let rawQueue = payload["queue"] as? [[String: Any]] {
            queue = rawQueue.compactMap { item in
                guard let idx = item["index"] as? Int,
                      let title = item["title"] as? String else { return nil }
                return WatchQueueEntry(
                    index: idx,
                    videoId: (item["videoId"] as? String) ?? "\(idx)",
                    title: title,
                    artist: (item["artist"] as? String) ?? "",
                    isCurrent: (item["isCurrent"] as? Bool) ?? false
                )
            }
        }
    }
}

#if canImport(WatchConnectivity)
extension WatchSessionManager: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: (any Error)?) {
        Task { @MainActor in
            self.isReachable = session.isReachable
            self.apply(payload: session.receivedApplicationContext)
            if activationState == .activated {
                self.requestSync()
            }
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor in
            self.isReachable = session.isReachable
            if session.isReachable { self.requestSync() }
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        nonisolated(unsafe) let copy = applicationContext
        Task { @MainActor in self.apply(payload: copy) }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        nonisolated(unsafe) let copy = message
        Task { @MainActor in self.apply(payload: copy) }
    }
}
#endif

// MARK: - watchOS Views

private struct WatchRootView: View {
    @Bindable var session: WatchSessionManager

    var body: some View {
        TabView {
            WatchNowPlayingView(session: session)
            WatchQueueView(session: session)
        }
        .tabViewStyle(.verticalPage)
    }
}

private struct WatchNowPlayingView: View {
    @Bindable var session: WatchSessionManager
    private let accent = Color(red: 1.0, green: 0.30, blue: 0.43)

    var body: some View {
        ZStack {
            // Subtle blurred artwork backdrop
            if let data = session.artworkData, let img = UIImage(data: data) {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFill()
                    .blur(radius: 18)
                    .opacity(0.35)
                    .ignoresSafeArea()
            }

            VStack(spacing: 8) {
                VStack(spacing: 2) {
                    Text(session.title)
                        .font(.headline)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                    Text(session.artist)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 6)

                HStack(spacing: 14) {
                    Button { session.previousTrack() } label: {
                        Image(systemName: "backward.fill")
                            .font(.system(size: 18, weight: .semibold))
                    }
                    .buttonStyle(.plain)

                    Button { session.togglePlayPause() } label: {
                        Image(systemName: session.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                            .font(.system(size: 44))
                            .foregroundStyle(accent)
                    }
                    .buttonStyle(.plain)

                    Button { session.nextTrack() } label: {
                        Image(systemName: "forward.fill")
                            .font(.system(size: 18, weight: .semibold))
                    }
                    .buttonStyle(.plain)
                }

                HStack(spacing: 10) {
                    Button { session.toggleLike() } label: {
                        Image(systemName: session.isLiked ? "heart.fill" : "heart")
                            .foregroundStyle(session.isLiked ? accent : .secondary)
                    }
                    .buttonStyle(.plain)

                    ProgressView(value: session.volume, total: 1)
                        .tint(accent)
                        .frame(maxWidth: .infinity)

                    Image(systemName: "speaker.wave.2.fill")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
            }
        }
        .focusable()
        .digitalCrownRotation($session.volume, from: 0, through: 1, by: 0.05, sensitivity: .medium, isContinuous: false, isHapticFeedbackEnabled: true)
    }
}

private struct WatchQueueView: View {
    @Bindable var session: WatchSessionManager

    var body: some View {
        NavigationStack {
            List {
                if session.queue.isEmpty {
                    Text("Queue is empty")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(session.queue) { entry in
                        Button {
                            session.jump(to: entry.index)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.title)
                                    .font(.footnote.weight(entry.isCurrent ? .bold : .regular))
                                    .foregroundStyle(entry.isCurrent ? Color(red: 1.0, green: 0.30, blue: 0.43) : .primary)
                                    .lineLimit(1)
                                Text(entry.artist)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Up Next")
        }
    }
}
#endif
