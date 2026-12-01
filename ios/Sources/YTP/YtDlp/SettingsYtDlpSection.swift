#if os(iOS)
import SwiftUI
import YTPCore

/// Settings → yt-dlp (web Settings.tsx `System`, checklist 91): version line and "Update yt-dlp".
struct SettingsYtDlpSection: View {
    @Environment(AppModel.self) private var model
    @State private var line = ""
    @State private var pending: String?
    @State private var busy = false

    var body: some View {
        if !model.youtubeOn {
            Panel("yt-dlp", dot: .off) {
                MutedText("Not used while YouTube is off in Audio sources.")
            }
        } else {
            Panel("yt-dlp", dot: YtDlpEngine.isBundled ? .ok : .warn) {
                Text(line).font(.ytp(13)).foregroundStyle(Theme.text)
                if let pending {
                    MutedText("yt-dlp \(pending) is downloaded and will be used after you restart the app.")
                }
                MutedText("YouTube changes often; if playback breaks, updating yt-dlp usually fixes it.")
                Button(busy ? "Updating…" : "Update yt-dlp") { update() }
                    .buttonStyle(.pill(small: true))
                    .disabled(busy || !YtDlpEngine.isBundled)
            }
            .task { await reload() }
        }
    }

    private func reload() async {
        let engine = YtDlpEngine.shared
        guard YtDlpEngine.isBundled else {
            line = "Not included in this build · the built-in resolver plays YouTube"
            pending = nil
            return
        }
        let tag = await engine.pendingUpdateTag()
        switch await engine.state {
        case .ready(let info):
            line = "Version \(info.version ?? "unknown") · \(info.updated ? "downloaded update" : "bundled") · Python \(info.python ?? "?")"
            pending = tag != nil && tag != info.version ? tag : nil
        case .failed(let message):
            line = "Failed to load (\(message)) · the built-in resolver plays YouTube"
            pending = tag
        case .idle:
            // Python starts on the first YouTube play; until then show what the next start will load.
            line = "Version \(tag ?? YtDlpEngine.bundledVersion ?? "unknown") · \(tag != nil ? "downloaded update" : "bundled") · not started yet"
            pending = nil
        }
    }

    private func update() {
        busy = true
        Task {
            defer { busy = false }
            do {
                switch try await YtDlpUpdater(http: AppEnvironment.shared.http, engine: .shared).update() {
                case .upToDate(let v): model.showToast("yt-dlp \(v) is the latest version")
                case .installed(let v): model.showToast("yt-dlp \(v) — restart the app to use it")
                }
            } catch {
                model.showError(error)
            }
            await reload()
        }
    }
}
#endif
