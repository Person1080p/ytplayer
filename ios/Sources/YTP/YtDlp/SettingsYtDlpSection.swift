#if os(iOS)
import SwiftUI
import YTPCore

/// Settings → yt-dlp (web Settings.tsx `System`, checklist 91): version line and "Update yt-dlp". A pushed page.
struct SettingsYtDlpSection: View {
    @Environment(AppModel.self) private var model
    @State private var line = ""
    @State private var pending: String?
    @State private var busy = false

    var body: some View {
        List {
            if !model.youtubeOn {
                SettingsGroup { SettingsNote("Not used while YouTube is off in Audio sources.") }
            } else {
                SettingsGroup("Version", footer: "If playback breaks, updating usually fixes it.",
                              info: "YouTube changes often; if playback breaks, updating yt-dlp usually fixes it. An update is used after you restart the app.") {
                    Text(line).foregroundStyle(Theme.text)
                    if let pending { SettingsNote("yt-dlp \(pending) is downloaded; restart the app to use it.") }
                    Button(busy ? "Updating…" : "Update yt-dlp") { update() }.disabled(busy || !YtDlpEngine.isBundled)
                }
            }
        }
        .settingsPage("yt-dlp")
        .task { await reload() }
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

/// Short version string for the Settings root row.
enum YtDlpInfo {
    static func shortVersion() async -> String {
        guard YtDlpEngine.isBundled else { return "Not included" }
        let tag = await YtDlpEngine.shared.pendingUpdateTag()
        if case .ready(let info) = await YtDlpEngine.shared.state, let v = info.version { return v }
        return tag ?? YtDlpEngine.bundledVersion ?? ""
    }
}
#endif
