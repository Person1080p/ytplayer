#if os(iOS)
import SwiftUI
import YTPCore

/// Settings sections for Offline Mode, Wi-Fi / Cellular quality budgets, and explicit offline downloads.
/// Can be embedded inside `OfflineSongsPage` or presented standalone via `SettingsDownloadsPage`.
struct SettingsDownloadsSection: View {
    var downloads: OfflineDownloadManager? = nil

    @Environment(AppModel.self) private var model
    @Environment(OfflineDownloadManager.self) private var envDownloads: OfflineDownloadManager?
    @State private var confirmClearDownloads = false

    private var manager: OfflineDownloadManager? { downloads ?? envDownloads }

    var body: some View {
        let d = model.status.device
        let downloadedCount = manager?.downloadedIDs.count ?? 0
        let downloadedBytes = manager?.totalDownloadedBytes ?? 0
        let activeCount = manager?.activeCount ?? 0

        Group {
            SettingsGroup(
                "Offline mode",
                footer: "When on, the app avoids network streaming and plays only tracks already on this device."
            ) {
            Toggle(
                isOn: Binding(
                    get: { d.offlineMode },
                    set: { value in
                        model.updateDevice { $0.offlineMode = value }
                        model.showToast(value ? "Offline Mode on" : "Offline Mode off")
                    }
                )
            ) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Offline Mode")
                        .foregroundStyle(Theme.text)
                    Text("Only play downloaded, cached, and local folder tracks")
                        .font(.footnote)
                        .foregroundStyle(Theme.muted)
                }
            }
            .tint(Theme.accent)
        }

        SettingsGroup(
            "Streaming quality",
            footer: "Pick separate audio quality targets for Wi-Fi and cellular connections.",
            info: "Auto adapts to measured connection speed. High uses full quality (YouTube ~130 kbps, Plex/Jellyfin direct play). Normal caps around 96 kbps. Low caps around 48 kbps for weak cellular links."
        ) {
            Picker(
                "Wi-Fi Audio Quality",
                selection: Binding(
                    get: { d.wifiQuality },
                    set: { value in
                        model.updateDevice {
                            $0.wifiQuality = value
                            $0.quality = value
                        }
                    }
                )
            ) {
                qualityOptions
            }
            Picker(
                "Cellular Audio Quality",
                selection: Binding(
                    get: { d.cellularQuality },
                    set: { value in
                        model.updateDevice { $0.cellularQuality = value }
                    }
                )
            ) {
                qualityOptions
            }
        }

        SettingsGroup(
            "Explicit downloads",
            footer: downloadsFooter(count: downloadedCount, bytes: downloadedBytes, active: activeCount),
            info: "Songs and playlists you explicitly download stay on this iPhone permanently and are protected from automatic cache expiry."
        ) {
            Toggle(
                "Download over Wi-Fi only",
                isOn: Binding(
                    get: { d.downloadOverWifiOnly },
                    set: { value in model.updateDevice { $0.downloadOverWifiOnly = value } }
                )
            )
            .tint(Theme.accent)

            LabeledContent("Downloaded tracks") {
                Text(downloadedCount == 0 ? "None" : "\(downloadedCount) · \(Format.bytes(downloadedBytes))")
                    .foregroundStyle(Theme.muted)
                    .monospacedDigit()
            }

            if activeCount > 0 {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(Theme.accent)
                    Text("Downloading \(activeCount) track\(activeCount == 1 ? "" : "s")…")
                        .font(.footnote)
                        .foregroundStyle(Theme.muted)
                    Spacer(minLength: 0)
                }
            }

            if downloadedCount > 0 || activeCount > 0 {
                Button("Clear all downloads", role: .destructive) {
                    confirmClearDownloads = true
                }
            }
        }
        }
        .task {
            await manager?.refresh()
        }
        .confirmationDialog(
            "Remove all \(downloadedCount) downloaded track\(downloadedCount == 1 ? "" : "s") from this device?",
            isPresented: $confirmClearDownloads,
            titleVisibility: .visible
        ) {
            Button("Clear all downloads", role: .destructive) {
                manager?.removeAllDownloads()
                model.showToast("All downloads cleared")
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    @ViewBuilder
    private var qualityOptions: some View {
        Text("Auto").tag(QualityPref.auto)
        Text("High").tag(QualityPref.high)
        Text("Normal").tag(QualityPref.normal)
        Text("Low").tag(QualityPref.low)
    }

    private func downloadsFooter(count: Int, bytes: Int64, active: Int) -> String {
        if active > 0 {
            return "\(count) downloaded (\(Format.bytes(bytes))) · \(active) in progress"
        }
        if count == 0 {
            return "Download albums, playlists, or individual songs to listen offline."
        }
        return "\(count) track\(count == 1 ? "" : "s") saved offline (\(Format.bytes(bytes))) · protected from cache cleanup."
    }
}

/// Dedicated management page wrapping `SettingsDownloadsSection`.
struct SettingsDownloadsPage: View {
    var downloads: OfflineDownloadManager? = nil

    var body: some View {
        List {
            SettingsDownloadsSection(downloads: downloads)
        }
        .listStyle(.insetGrouped)
        .settingsPage("Offline & downloads")
    }
}
#endif
