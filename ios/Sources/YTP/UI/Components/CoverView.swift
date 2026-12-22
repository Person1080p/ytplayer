#if os(iOS)
import SwiftUI
import YTPCore
import YTPData

/// Artwork with the placeholder, round variant and the "no audio" badge (spec-ui 2.5, 3.1).
struct CoverView: View {
    let src: String?
    var size: CGFloat = 48
    var round = false
    var videoId: String?
    var radius: CGFloat?
    /// Cross-fade to a new image (track changes in Now Playing / the mini player) instead of swapping it at once.
    var crossfade = false
    /// The song this cover belongs to: when given, a better album cover from the Artwork sources replaces the
    /// thumbnail once found (cross-faded; the thumbnail shows meanwhile).
    var track: Track?

    @Environment(AppModel.self) private var model
    @State private var image: UIImage?

    var body: some View {
        let corner = radius ?? (size >= 100 ? 8 : 6)
        ZStack {
            Theme.bg3
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
                    .id(ObjectIdentifier(image))
                    .transition(.opacity)
            } else {
                Text("♪").font(.system(size: max(14, size * 0.4))).foregroundStyle(Theme.muted)
            }
            if let videoId, model.missing.contains(videoId) {
                Color.black.opacity(0.45)
                let d = min(44, max(16, size * 0.42))
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: d)).symbolRenderingMode(.palette)
                    .foregroundStyle(.white, Theme.missing)
                    .accessibilityLabel("No audio")
                    .accessibilityHint("No audio found for this song. Pick one with ⋯ → Change audio source.")
            }
        }
        .frame(width: size, height: size)
        .clipShape(round ? AnyShape(Circle()) : AnyShape(RoundedRectangle(cornerRadius: corner)))
        .task(id: "\(src ?? "")|\(track?.videoId ?? "")|\(track == nil ? 0 : model.artworkVersion)") { await load() }
    }

    private func load() async {
        let artwork = AppEnvironment.shared.data.artwork
        // Already looked up: go straight to the album cover, no thumbnail flash.
        if let track, let better = await Task.detached(priority: .userInitiated, operation: { artwork.cachedCover(for: track) }).value {
            if await show(better) { return }
        }
        guard let s = src, !s.isEmpty else {
            image = nil
            if let track { await upgradeCover(for: track, artwork: artwork) }
            return
        }
        await show(s)
        if let track, !Task.isCancelled { await upgradeCover(for: track, artwork: artwork) }
    }

    private func upgradeCover(for track: Track, artwork: ArtworkResolver) async {
        let high = size >= 120
        // Small list thumbnails settle briefly so fast scrolling doesn't flood artwork APIs.
        if !high {
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled else { return }
        }
        let better = await artwork.betterCover(for: track, priority: high ? .high : .low)
        guard !Task.isCancelled, let better else { return }
        _ = await show(better, upgrade: true)
    }

    /// Loads `source` (https or pseudo URL) and shows it; false when it couldn't be fetched (an upgrade keeps the
    /// current image then). An upgrade always cross-fades.
    @discardableResult
    private func show(_ source: String, upgrade: Bool = false) async -> Bool {
        let img: UIImage?
        if source.hasPrefix("data:image/"), let range = source.range(of: ";base64,"),
           let data = Data(base64Encoded: String(source[range.upperBound...]), options: .ignoreUnknownCharacters) {
            img = UIImage(data: data)
        } else {
            let url: URL?
            if source.hasPrefix("http://") || source.hasPrefix("https://") {
                url = URL(string: source)
            } else {
                url = await AppEnvironment.shared.data.artwork.url(for: source)
            }
            img = if let url { await ImageCache.shared.image(for: url) } else { nil }
        }
        guard !Task.isCancelled else { return false }
        guard let img else { if !upgrade { image = nil }; return false }
        guard img !== image else { return true }
        if upgrade || crossfade { withAnimation(Motion.crossfade) { image = img } } else { image = img }
        return true
    }
}
#endif
