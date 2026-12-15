#if os(iOS)
import SwiftUI
import YTPCore

/// Artwork with the placeholder, round variant and the "no audio" badge (spec-ui 2.5, 3.1).
struct CoverView: View {
    let src: String?
    var size: CGFloat = 48
    var round = false
    var videoId: String?
    var radius: CGFloat?
    /// Cross-fade to a new image (track changes in Now Playing / the mini player) instead of swapping it at once.
    var crossfade = false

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
        .task(id: src) { await load() }
    }

    private func load() async {
        guard let s = src, !s.isEmpty else { image = nil; return }
        let url: URL?
        if s.hasPrefix("http://") || s.hasPrefix("https://") {
            url = URL(string: s)
        } else {
            url = await AppEnvironment.shared.data.artwork.url(for: s)
        }
        guard let url else { image = nil; return }
        let img = await ImageCache.shared.image(for: url)
        guard !Task.isCancelled, img !== image else { return }
        if crossfade { withAnimation(Motion.crossfade) { image = img } } else { image = img }
    }
}
#endif
