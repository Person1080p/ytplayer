#if os(iOS)
import SwiftUI
import YTPCore

/// Compact status badge shown beside tracks in rows: green checkmark when downloaded,
/// circular progress ring while downloading, subtle clock/arrow while queued, warning on failure.
struct TrackDownloadBadge: View {
    let videoId: String
    var downloads: OfflineDownloadManager? = nil
    @Environment(OfflineDownloadManager.self) private var envDownloads: OfflineDownloadManager?

    private var manager: OfflineDownloadManager? { downloads ?? envDownloads }

    var body: some View {
        if let manager {
            switch manager.state(for: videoId) {
            case .downloaded:
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.ok)
                    .accessibilityLabel("Downloaded")
            case .queued:
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Theme.muted)
                    .accessibilityLabel("Queued for download")
            case .downloading(let progress):
                DownloadProgressRing(progress: progress, size: 14, lineWidth: 2)
                    .accessibilityLabel("Downloading \(Int((progress * 100).rounded())) percent")
            case .failed:
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.warn)
                    .accessibilityLabel("Download failed")
            case .notDownloaded:
                EmptyView()
            }
        }
    }
}

/// Drop-in download action button for collection headers (`PlaylistDetailView`, `CollectionView`,
/// `SpotifyPlaylistView`, `ScrobblePlaylistView`): Download → circular progress ring + cancel → Downloaded (tap to remove).
struct CollectionDownloadButton: View {
    let tracks: [Track]
    var collectionId: String? = nil
    var downloads: OfflineDownloadManager? = nil

    @Environment(OfflineDownloadManager.self) private var envDownloads: OfflineDownloadManager?
    @State private var confirmRemove = false

    private var manager: OfflineDownloadManager? { downloads ?? envDownloads }

    var body: some View {
        if let manager {
            let prog = manager.progress(for: tracks)
            Group {
                if prog.isDownloading {
                    Button {
                        Haptics.light()
                        manager.cancel(tracks: tracks)
                    } label: {
                        HStack(spacing: 7) {
                            ZStack {
                                DownloadProgressRing(progress: prog.fraction, size: 15, lineWidth: 2)
                                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                                    .fill(Theme.accent)
                                    .frame(width: 5, height: 5)
                            }
                            Text("\(prog.completed)/\(prog.total)")
                                .monospacedDigit()
                        }
                    }
                    .buttonStyle(.glassCapsule())
                    .accessibilityLabel("Cancel download, \(prog.completed) of \(prog.total) downloaded")
                } else if prog.isComplete {
                    Button {
                        Haptics.light()
                        confirmRemove = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(Theme.ok)
                            Text("Downloaded")
                        }
                    }
                    .buttonStyle(.glassCapsule())
                    .accessibilityLabel("Downloaded, tap to remove")
                } else {
                    Button {
                        Haptics.light()
                        manager.download(tracks: tracks, collectionId: collectionId)
                    } label: {
                        Label(
                            prog.completed > 0 ? "Download (\(prog.total - prog.completed))" : "Download",
                            systemImage: "arrow.down.circle"
                        )
                    }
                    .buttonStyle(.glassCapsule())
                    .disabled(tracks.isEmpty)
                    .accessibilityLabel("Download \(tracks.count) tracks for offline listening")
                }
            }
            .confirmationDialog(
                "Remove \(tracks.count) downloaded track\(tracks.count == 1 ? "" : "s") from this device?",
                isPresented: $confirmRemove,
                titleVisibility: .visible
            ) {
                Button("Remove downloads", role: .destructive) {
                    manager.removeDownloads(tracks: tracks)
                }
                Button("Cancel", role: .cancel) {}
            }
        }
    }
}

/// Reusable menu row for `TrackMenuSheet`: "Download for offline" / "Cancel download" / "Remove download".
struct TrackDownloadActionRow: View {
    let track: Track
    var collectionId: String? = nil
    var downloads: OfflineDownloadManager? = nil
    var onAction: (() -> Void)? = nil

    @Environment(OfflineDownloadManager.self) private var envDownloads: OfflineDownloadManager?

    private var manager: OfflineDownloadManager? { downloads ?? envDownloads }

    var body: some View {
        if let manager {
            let st = manager.state(for: track.videoId)
            Button {
                Haptics.light()
                switch st {
                case .notDownloaded, .failed:
                    manager.download(track: track, collectionId: collectionId)
                case .queued, .downloading:
                    manager.cancel(videoId: track.videoId)
                case .downloaded:
                    manager.removeDownload(videoId: track.videoId)
                }
                onAction?()
            } label: {
                HStack(spacing: 14) {
                    leadingIcon(for: st)
                        .frame(width: 24)
                    Text(label(for: st))
                        .font(.ytp(16))
                        .foregroundStyle(Theme.text)
                    Spacer()
                }
                .padding(.vertical, 13)
                .padding(.horizontal, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.pressScaleRow)
        }
    }

    @ViewBuilder
    private func leadingIcon(for state: DownloadState) -> some View {
        switch state {
        case .notDownloaded, .failed:
            Image(systemName: "arrow.down.circle")
                .font(.system(size: 18))
                .foregroundStyle(Theme.text)
                .contentTransition(.symbolEffect(.replace))
        case .queued:
            Image(systemName: "xmark.circle")
                .font(.system(size: 18))
                .foregroundStyle(Theme.warn)
                .contentTransition(.symbolEffect(.replace))
        case .downloading(let progress):
            DownloadProgressRing(progress: progress, size: 18, lineWidth: 2.2)
        case .downloaded:
            Image(systemName: "trash")
                .font(.system(size: 18))
                .foregroundStyle(Theme.danger)
                .contentTransition(.symbolEffect(.replace))
        }
    }

    private func label(for state: DownloadState) -> String {
        switch state {
        case .notDownloaded: return "Download for offline"
        case .failed: return "Retry download"
        case .queued: return "Cancel download"
        case .downloading(let progress): return "Cancel download (\(Int((progress * 100).rounded()))%)"
        case .downloaded: return "Remove download"
        }
    }
}

/// Shared circular progress ring used by `TrackDownloadBadge`, `CollectionDownloadButton`, and `TrackDownloadActionRow`.
private struct DownloadProgressRing: View {
    let progress: Double
    var size: CGFloat = 15
    var lineWidth: CGFloat = 2

    var body: some View {
        let clamped = min(1, max(0.06, progress))
        ZStack {
            Circle()
                .stroke(Theme.line, lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: clamped)
                .stroke(Theme.accent, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.linear(duration: 0.15), value: clamped)
        }
        .frame(width: size, height: size)
    }
}
#endif
