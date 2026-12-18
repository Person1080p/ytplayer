#if os(iOS)
import SwiftUI
import UIKit
import YTPCore
import YTPData

/// Song Credits & Track Info sheet: metadata, audio/file details, listening stats, and album/artist navigation.
struct TrackInfoSheet: View {
    let track: Track
    var initialInfo: TrackFileInfo?

    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player
    @Environment(\.dismiss) private var dismiss

    @State private var info: TrackFileInfo

    init(track: Track, initialInfo: TrackFileInfo? = nil) {
        self.track = track
        self.initialInfo = initialInfo
        _info = State(initialValue: initialInfo ?? TrackFileInfo(track: track))
    }

    private var org: PlaylistOrganizationStore {
        PlaylistOrganizationStore(db: AppEnvironment.shared.store.db, clock: SystemClock(), changes: AppEnvironment.shared.changes)
    }

    var body: some View {
        NavigationStack {
            List {
                headerSection
                creditsSection
                audioDetailsSection
                statsSection
                actionsSection
            }
            .listStyle(.insetGrouped)
            .sheetListBackground()
            .navigationTitle("Track info")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { close() }
                }
            }
        }
        .preferredColorScheme(.dark)
        .task(id: track.videoId) { await loadDetails() }
    }

    // MARK: - Sections

    private var headerSection: some View {
        Section {
            HStack(spacing: 14) {
                CoverView(src: track.thumbnail, size: 76, videoId: track.videoId, radius: 10, track: track)
                VStack(alignment: .leading, spacing: 4) {
                    Text(track.title)
                        .font(.ytp(17, .semibold))
                        .foregroundStyle(Theme.text)
                        .lineLimit(2)
                    Text(track.artist.isEmpty ? "Unknown Artist" : track.artist)
                        .font(.ytp(14))
                        .foregroundStyle(Theme.muted)
                        .lineLimit(2)
                    if let album = track.album, !album.isEmpty {
                        Text(album)
                            .font(.ytp(13))
                            .foregroundStyle(Theme.muted.opacity(0.85))
                            .lineLimit(1)
                    }
                    HStack(spacing: 8) {
                        sourcePill(info.sourceLabel)
                        if let duration = track.duration, duration > 0 {
                            Text(Format.time(duration))
                                .font(.ytp(12).monospacedDigit())
                                .foregroundStyle(Theme.muted)
                        }
                    }
                    .padding(.top, 2)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 4)
        }
        .listRowBackground(Theme.bg2)
    }

    private var creditsSection: some View {
        Section("Song Credits") {
            detailRow("Title", value: track.title)
            if !track.artist.isEmpty {
                HStack {
                    detailRow("Artist", value: track.artist)
                    if model.youtubeOn {
                        Button {
                            close()
                            model.goToArtist(named: track.artist)
                        } label: {
                            Label("Artist", systemImage: "chevron.right")
                                .labelStyle(.iconOnly)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(Theme.accent)
                                .frame(width: 28, height: 28)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Go to \(Format.firstArtist(track.artist))")
                    }
                }
            }
            if let album = track.album, !album.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    detailRow("Album", value: album)
                    Button {
                        goToAlbum(album)
                    } label: {
                        Label("Go to Album", systemImage: "square.stack")
                    }
                    .buttonStyle(.pill(small: true))
                }
                .padding(.vertical, 2)
            }
            detailRow("Duration", value: Format.time(track.duration))
            detailRow("Track ID", value: track.videoId, monospaced: true)
        }
        .listRowBackground(Theme.bg2)
    }

    private var audioDetailsSection: some View {
        Section("Audio & File Details") {
            detailRow("Source", value: info.sourceLabel)
            if let codec = info.codec, !codec.isEmpty {
                detailRow("Codec", value: codec.uppercased())
            }
            if let kbps = info.bitrateKbps, kbps > 0 {
                detailRow("Bitrate", value: "\(kbps) kbps")
            }
            if let bytes = info.fileSizeBytes, bytes > 0 {
                detailRow("File Size", value: formatFileSize(bytes))
            }
            detailRow("Offline Status", value: offlineStatusLabel)
            if let loudness = info.loudnessDb {
                detailRow("Loudness", value: String(format: "%.1f dB", loudness))
            }
            if let path = info.filePath, !path.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Local File Path")
                        .font(.ytp(12))
                        .foregroundStyle(Theme.muted)
                    Text(path)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(Theme.text.opacity(0.9))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 2)
            }
        }
        .listRowBackground(Theme.bg2)
    }

    private var statsSection: some View {
        Section("Listening Stats") {
            detailRow("Play Count", value: "\(info.playCount.formatted()) play\(info.playCount == 1 ? "" : "s")")
            if let last = info.lastPlayedAt, last > 0 {
                let date = Date(timeIntervalSince1970: TimeInterval(last))
                let now = Int(Date().timeIntervalSince1970)
                detailRow("Last Played", value: "\(Format.ago(last, now: now)) · \(date.formatted(date: .abbreviated, time: .shortened))")
            } else {
                detailRow("Last Played", value: "Never")
            }
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Library Status")
                        .font(.ytp(12))
                        .foregroundStyle(Theme.muted)
                    Text(inLibrary ? "In Your Library" : "Not in Library")
                        .font(.ytp(15))
                        .foregroundStyle(inLibrary ? Theme.ok : Theme.text)
                }
                Spacer()
                Button {
                    Task {
                        let next = !inLibrary
                        _ = await model.setLiked(track, liked: next)
                        info.inLibrary = model.likedIDs.contains(track.videoId)
                    }
                } label: {
                    Label(inLibrary ? "Remove" : "Add", systemImage: inLibrary ? "heart.fill" : "heart")
                }
                .buttonStyle(.pill(inLibrary ? .on : .ghost, small: true))
            }
            .padding(.vertical, 2)
        }
        .listRowBackground(Theme.bg2)
    }

    private var actionsSection: some View {
        Section {
            Button {
                copyMetadata()
            } label: {
                HStack {
                    Label("Copy Metadata", systemImage: "doc.on.doc")
                        .font(.ytp(15, .medium))
                        .foregroundStyle(Theme.text)
                    Spacer()
                }
            }
        }
        .listRowBackground(Theme.bg2)
    }

    // MARK: - Helpers

    private var inLibrary: Bool {
        model.likedIDs.contains(track.videoId) || info.inLibrary
    }

    private var offlineStatusLabel: String {
        if MediaID.isLocalId(track.videoId) { return "On Device (Music Folder)" }
        if info.isExplicitlyDownloaded && info.isCached { return "Downloaded (Pinned Offline)" }
        if info.isExplicitlyDownloaded { return "Marked for Download" }
        if info.isCached { return "Cached on Device" }
        return "Streaming Only"
    }

    private func sourcePill(_ label: String) -> some View {
        Text(label.uppercased())
            .font(.ytp(10, .bold))
            .tracking(0.4)
            .foregroundStyle(.white)
            .padding(.vertical, 2)
            .padding(.horizontal, 7)
            .background(Capsule().fill(sourceColor(label)))
    }

    private func sourceColor(_ label: String) -> Color {
        switch label.lowercased() {
        case "plex": return Theme.plex
        case "jellyfin": return Theme.jellyfinBadge
        case "music folder", "local folder": return Theme.folderBadge
        case "cached", "cache": return Theme.ok
        default: return Theme.youtubeBadge
        }
    }

    private func detailRow(_ label: String, value: String, monospaced: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.ytp(12))
                .foregroundStyle(Theme.muted)
            Text(value)
                .font(monospaced ? .system(size: 13, design: .monospaced) : .ytp(15))
                .foregroundStyle(Theme.text)
                .textSelection(.enabled)
        }
        .padding(.vertical, 2)
    }

    private func formatFileSize(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }

    private func goToAlbum(_ album: String) {
        let artist = Format.firstArtist(track.artist)
        let q = artist.isEmpty ? album : "\(album) \(artist)"
        close()
        model.nowPlayingOpen = false
        model.openSearch(q: q, tab: "albums")
    }

    private func close() {
        if model.sheet != nil { model.closeSheet() }
        dismiss()
    }

    private func copyMetadata() {
        var lines: [String] = [
            "Title: \(track.title)",
            "Artist: \(track.artist)"
        ]
        if let album = track.album, !album.isEmpty { lines.append("Album: \(album)") }
        if let duration = track.duration { lines.append("Duration: \(Format.time(duration))") }
        lines.append("Source: \(info.sourceLabel)")
        if let codec = info.codec, !codec.isEmpty { lines.append("Codec: \(codec.uppercased())") }
        if let kbps = info.bitrateKbps, kbps > 0 { lines.append("Bitrate: \(kbps) kbps") }
        if let bytes = info.fileSizeBytes, bytes > 0 { lines.append("Size: \(formatFileSize(bytes))") }
        if let path = info.filePath, !path.isEmpty { lines.append("Path: \(path)") }
        lines.append("Plays: \(info.playCount)")
        lines.append("ID: \(track.videoId)")

        UIPasteboard.general.string = lines.joined(separator: "\n")
        Haptics.light()
        model.showToast("Copied track metadata")
    }

    private func loadDetails() async {
        let env = AppEnvironment.shared
        var built = initialInfo ?? TrackFileInfo(track: track)

        // 1. Check active player snapshot if this is the currently loaded track.
        let isActiveTrack = player.queue.current?.track.videoId == track.videoId
        if isActiveTrack {
            if let src = player.snapshot.source {
                built.sourceLabel = src.label
            }
            if built.bitrateKbps == nil, let kbps = player.snapshot.streamKbps {
                built.bitrateKbps = kbps
            }
        }

        // 2. Check local music folder index.
        if let folderRow = env.data.folder.row(id: track.videoId) {
            if !isActiveTrack || built.sourceLabel == "YouTube" {
                built.sourceLabel = "Music folder"
            }
            built.codec = built.codec ?? folderRow.codec
            built.fileSizeBytes = built.fileSizeBytes ?? (folderRow.size > 0 ? folderRow.size : nil)
            built.filePath = built.filePath ?? folderRow.path
            if built.bitrateKbps == nil, let dur = folderRow.duration ?? track.duration, dur > 0, folderRow.size > 0 {
                built.bitrateKbps = Int((Double(folderRow.size) * 8.0) / (Double(dur) * 1000.0))
            }
        } else if let pick = env.data.folder.pick(for: track.videoId), case .picked(let fid) = pick,
                  let folderRow = env.data.folder.row(id: fid) {
            if !isActiveTrack { built.sourceLabel = "Music folder" }
            built.codec = built.codec ?? folderRow.codec
            built.fileSizeBytes = built.fileSizeBytes ?? (folderRow.size > 0 ? folderRow.size : nil)
            built.filePath = built.filePath ?? folderRow.path
        }

        // 3. Check audio cache & explicit downloads.
        let cachedURL = await env.audioCache.freshFile(for: track.videoId, budgetKbps: nil)
        built.isCached = cachedURL != nil
        built.isExplicitlyDownloaded = org.isExplicitlyDownloaded(videoId: track.videoId)
        if let cachedURL {
            if !isActiveTrack && built.sourceLabel == "YouTube" {
                built.sourceLabel = "Cached"
            }
            if built.filePath == nil {
                built.filePath = cachedURL.path
            }
            if built.codec == nil {
                let ext = cachedURL.pathExtension.lowercased()
                built.codec = ext == "m4a" ? "AAC (M4A)" : (ext.isEmpty ? nil : ext.uppercased())
            }
            if let attrs = try? FileManager.default.attributesOfItem(atPath: cachedURL.path),
               let size = (attrs[.size] as? NSNumber)?.int64Value, size > 0 {
                built.fileSizeBytes = built.fileSizeBytes ?? size
                if built.bitrateKbps == nil, let dur = track.duration, dur > 0 {
                    built.bitrateKbps = Int((Double(size) * 8.0) / (Double(dur) * 1000.0))
                }
            }
        }

        // 4. Fallback source inference from MediaID / matched libraries.
        if built.sourceLabel == "YouTube" {
            if MediaID.isPlexId(track.videoId) {
                built.sourceLabel = "Plex"
            } else if MediaID.isJellyfinId(track.videoId) {
                built.sourceLabel = "Jellyfin"
            } else if MediaID.isLocalId(track.videoId) {
                built.sourceLabel = "Music folder"
            } else if let match = org.matchedSourceMeta(videoId: track.videoId) {
                built.sourceLabel = match.source
                built.codec = built.codec ?? match.codec
            }
        } else if built.codec == nil, let match = org.matchedSourceMeta(videoId: track.videoId) {
            built.codec = match.codec
        }

        // 5. Listening stats & library membership.
        let stats = org.trackPlayStats(videoId: track.videoId)
        built.playCount = stats.playCount
        built.lastPlayedAt = stats.lastPlayedAt
        built.inLibrary = model.likedIDs.contains(track.videoId)

        info = built
    }
}
#endif
