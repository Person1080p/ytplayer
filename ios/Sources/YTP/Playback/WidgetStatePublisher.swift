#if os(iOS)
import Foundation
import UIKit
import WidgetKit
import YTPCore
import YTPWidgetShared

/// Publishes the current playback snapshot and a compact 300x300 JPEG of the album art into the shared
/// App Group container so Home Screen, Lock Screen, and Control Center widgets stay fresh without touching
/// the main player's hot path or spamming timeline reloads during scrubbing.
@MainActor
final class WidgetStatePublisher {
    private var lastState: WidgetNowPlayingState?
    private var artworkVersion = 0
    private var artworkTrackID: String?
    private var reloadTask: Task<Void, Never>?
    private var artworkEncodeTask: Task<Void, Never>?

    func publish(track: Track?, snapshot: PlayerSnapshot, queue: Queue) {
        let next: WidgetNowPlayingState
        if let track {
            let artMatches = artworkTrackID == track.videoId && (lastState?.hasArtwork ?? false)
            if artworkTrackID != track.videoId {
                artworkTrackID = track.videoId
                // Clear stale artwork from the previous track until the new image finishes encoding.
                Task.detached(priority: .utility) {
                    WidgetSharedStore.saveArtworkData(nil)
                }
            }
            let duration = snapshot.duration > 0 ? Int(snapshot.duration.rounded()) : (track.duration ?? 0)
            next = WidgetNowPlayingState(
                title: track.title,
                artist: track.artist,
                album: track.album,
                videoId: track.videoId,
                isPlaying: snapshot.playing,
                hasQueue: !queue.items.isEmpty,
                queueIndex: queue.index,
                queueCount: queue.items.count,
                sourceLabel: snapshot.source.map(Self.sourceLabel(for:)),
                durationSeconds: duration,
                updatedAt: Date().timeIntervalSince1970,
                artworkVersion: artworkVersion,
                hasArtwork: artMatches
            )
        } else if var kept = lastState {
            kept.isPlaying = false
            kept.hasQueue = false
            kept.updatedAt = Date().timeIntervalSince1970
            next = kept
        } else {
            next = .empty
        }

        guard changed(from: lastState, to: next) else { return }
        let immediate = lastState == nil || next.isPlaying != lastState?.isPlaying
        lastState = next
        let snapshotToWrite = next
        Task.detached(priority: .utility) {
            WidgetSharedStore.saveState(snapshotToWrite)
        }
        scheduleReload(immediate: immediate)
    }

    func publishArtwork(_ image: UIImage, for track: Track) {
        artworkEncodeTask?.cancel()
        let videoId = track.videoId
        artworkEncodeTask = Task.detached(priority: .utility) { [weak self] in
            let jpeg = Self.downsampleJPEG(image, maxDimension: 300, quality: 0.82)
            guard !Task.isCancelled, let jpeg else { return }
            WidgetSharedStore.saveArtworkData(jpeg)
            await MainActor.run { [weak self] in
                guard let self, self.artworkTrackID == videoId, var current = self.lastState else { return }
                self.artworkVersion += 1
                current.artworkVersion = self.artworkVersion
                current.hasArtwork = true
                current.updatedAt = Date().timeIntervalSince1970
                self.lastState = current
                let stateToWrite = current
                Task.detached(priority: .utility) {
                    WidgetSharedStore.saveState(stateToWrite)
                }
                self.scheduleReload(immediate: false)
            }
        }
    }

    func invalidateArtwork() {
        artworkEncodeTask?.cancel()
        artworkEncodeTask = nil
        if var current = lastState, current.hasArtwork {
            current.hasArtwork = false
            lastState = current
        }
        Task.detached(priority: .utility) {
            WidgetSharedStore.saveArtworkData(nil)
        }
    }

    private func changed(from old: WidgetNowPlayingState?, to new: WidgetNowPlayingState) -> Bool {
        guard let old else { return true }
        return old.title != new.title
            || old.artist != new.artist
            || old.album != new.album
            || old.videoId != new.videoId
            || old.isPlaying != new.isPlaying
            || old.hasQueue != new.hasQueue
            || old.queueIndex != new.queueIndex
            || old.queueCount != new.queueCount
            || old.sourceLabel != new.sourceLabel
            || old.hasArtwork != new.hasArtwork
            || old.artworkVersion != new.artworkVersion
    }

    private func scheduleReload(immediate: Bool) {
        reloadTask?.cancel()
        reloadTask = Task { @MainActor in
            if !immediate {
                try? await Task.sleep(for: .milliseconds(250))
            }
            guard !Task.isCancelled else { return }
            WidgetCenter.shared.reloadAllTimelines()
            if #available(iOS 18.0, *) {
                ControlCenter.shared.reloadAllControls()
            }
        }
    }

    private static func sourceLabel(for source: AudioSource) -> String {
        switch source {
        case .youtube: return "YouTube"
        case .cache: return "Cache"
        case .plex: return "Plex"
        case .jellyfin: return "Jellyfin"
        case .local: return "Local"
        }
    }

    private nonisolated static func downsampleJPEG(_ image: UIImage, maxDimension: CGFloat, quality: CGFloat) -> Data? {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }
        let longest = max(size.width, size.height)
        let scale = min(1.0, maxDimension / longest)
        let target = CGSize(width: max(1, (size.width * scale).rounded()),
                            height: max(1, (size.height * scale).rounded()))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: target, format: format)
        let rendered = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        return rendered.jpegData(compressionQuality: quality)
    }
}
#endif
