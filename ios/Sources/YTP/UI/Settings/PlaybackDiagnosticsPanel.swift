#if os(iOS)
import SwiftUI
import UIKit
import YTPCore
import YTPPlayback

/// Settings → Advanced → Playback diagnostics: the always-on ring buffer of player and track-boundary events
/// (`PlaybackDiagnostics`), newest first, with a Share log button that exports it as a .txt (tokens redacted).
struct PlaybackDiagnosticsPanel: View {
    @Environment(AppModel.self) private var model
    @State private var lines: [Line] = []
    @State private var exportURL: URL?

    struct Line: Identifiable { let id: Int; let text: String; let problem: Bool }

    var body: some View {
        List {
            SettingsGroup(footer: "The last \(PlaybackDiagnostics.shared.capacity) player events: track boundaries, sources, background time, the audio session and recoveries. Kept on this device; tokens are removed from the shared log. If playback stops by itself, tap Share log right after and send the file.") {
                if let url = exportURL {
                    ShareLink(item: url, preview: SharePreview("YTP playback log", image: Image(systemName: "doc.text"))) {
                        Label("Share log", systemImage: "square.and.arrow.up")
                    }
                } else {
                    SettingsNote("Preparing the log…")
                }
            }
            SettingsGroup("Recent events (newest first)") {
                if lines.isEmpty {
                    SettingsNote("No events recorded yet.")
                } else {
                    ForEach(lines) { l in
                        Text(l.text).font(.caption.monospaced())
                            .foregroundStyle(l.problem ? Theme.warn : Theme.text)
                            .textSelection(.enabled)
                    }
                }
            }
        }
        .settingsPage("Playback diagnostics")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("Refresh") { reload() }
                    Button("Clear", role: .destructive) {
                        PlaybackDiagnostics.shared.clear()
                        reload()
                    }
                } label: { Image(systemName: "ellipsis.circle") }
            }
        }
        .onAppear { reload() }
    }

    private func reload() {
        let all = PlaybackDiagnostics.shared.displayLines()
        let marks = ["failed", "[error]", "[recover]", "EXPIRED", "REFUSED", "can't", "silent", "stuck"]
        lines = all.enumerated().reversed().map { i, t in
            Line(id: i, text: t, problem: marks.contains { t.contains($0) })
        }
        exportURL = writeExport()
    }

    /// The export as `YTP-playback-<time>.txt` in the temporary folder (ShareLink shares the file).
    private func writeExport() -> URL? {
        let v = model.status.version
        let device = UIDevice.current
        let sources = AppEnvironment.shared.store.settings.string(SettingsKey.sources) ?? "default"
        let stamp = Int(Date().timeIntervalSince1970)
        let header = """
        YTP Music playback diagnostics
        exported: \(Date())
        app: \(v.version) (\(v.build))\(v.commit.map { " commit \($0)" } ?? "")
        device: \(device.model) · iOS \(device.systemVersion) · low power \(ProcessInfo.processInfo.isLowPowerModeEnabled ? "on" : "off")
        app state now: \(PlaybackTrace.appState)
        audio sources: \(sources)
        """
        let text = PlaybackDiagnostics.shared.exportText(header: header)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("YTP-playback-\(stamp).txt")
        do {
            try Data(text.utf8).write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }
}
#endif
