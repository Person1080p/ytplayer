#if os(iOS)
import SwiftUI
import UIKit
import YTPCore
import YTPData

/// Visual themes available for styled 1080×1350 Lyrics Cards.
enum LyricsCardTheme: String, CaseIterable, Identifiable {
    case midnightCrimson
    case albumGlow
    case obsidianGlass
    case vinylCream
    case neonDusk

    var id: String { rawValue }

    var title: String {
        switch self {
        case .midnightCrimson: return "Midnight Crimson"
        case .albumGlow: return "Album Glow"
        case .obsidianGlass: return "Obsidian Glass"
        case .vinylCream: return "Vinyl Cream"
        case .neonDusk: return "Neon Dusk"
        }
    }

    var primaryText: Color {
        self == .vinylCream ? Color(hex: 0x1a1714) : .white
    }

    var secondaryText: Color {
        self == .vinylCream ? Color(hex: 0x5c5347) : .white.opacity(0.72)
    }

    var accentColor: Color {
        switch self {
        case .midnightCrimson: return Color(hex: 0xff4d6d)
        case .albumGlow: return .white
        case .obsidianGlass: return Color(hex: 0x94a3ff)
        case .vinylCream: return Color(hex: 0xc22949)
        case .neonDusk: return Color(hex: 0xff6ec7)
        }
    }

    var swatchColors: [Color] {
        switch self {
        case .midnightCrimson: return [Color(hex: 0x1c0810), Color(hex: 0x701532)]
        case .albumGlow: return [Color(hex: 0x262630), Color(hex: 0x59425a)]
        case .obsidianGlass: return [Color(hex: 0x0b0d14), Color(hex: 0x242a42)]
        case .vinylCream: return [Color(hex: 0xf5efe3), Color(hex: 0xe3d5bc)]
        case .neonDusk: return [Color(hex: 0x180e3b), Color(hex: 0xa62666)]
        }
    }
}

/// Interactive Lyrics Card composer: pick up to 4 lines, select a theme, live-preview the card,
/// and export a crisp 1080×1350 PNG straight to the iOS Share Sheet.
struct LyricsShareSheet: View {
    let track: Track
    var initialLyrics: Lyrics?
    var initialLineIndex: Int?

    @Environment(\.dismiss) private var dismiss
    @State private var lines: [String] = []
    @State private var selectedIndices: Set<Int> = []
    @State private var theme: LyricsCardTheme = .midnightCrimson
    @State private var artwork: UIImage?
    @State private var loading = true
    @State private var limitNotice = false
    @State private var exporting = false

    private let maxLines = 4

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    cardPreviewSection
                    themePickerSection
                    lyricSelectionSection
                }
                .padding(.horizontal, Metrics.page)
                .padding(.vertical, 12)
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("Share Lyrics")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        ShareService.share(track: track)
                    } label: {
                        Image(systemName: "link")
                    }
                    .accessibilityLabel("Share track link")
                }
            }
            .safeAreaInset(edge: .bottom) {
                shareBar
            }
            .task(id: track.videoId) {
                await loadContent()
            }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - Sections

    private var selectedLines: [String] {
        let ordered = selectedIndices.sorted().compactMap { idx -> String? in
            lines.indices.contains(idx) ? lines[idx] : nil
        }
        if !ordered.isEmpty { return ordered }
        return ["\(track.title)"]
    }

    private var cardPreviewSection: some View {
        VStack(spacing: 8) {
            LyricsCardCanvas(
                track: track,
                artwork: artwork,
                lines: selectedLines,
                theme: theme,
                exportScale: false
            )
            .aspectRatio(1080.0 / 1350.0, contentMode: .fit)
            .frame(maxWidth: 320)
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .shadow(color: .black.opacity(0.45), radius: 22, y: 12)
            .overlay(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .stroke(Color.white.opacity(0.12), lineWidth: 1)
            )
            Text("Exports at 1080 × 1350 PNG")
                .font(.ytp(11, .medium))
                .foregroundStyle(Theme.muted)
        }
        .frame(maxWidth: .infinity)
    }

    private var themePickerSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Caption("Card Theme")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(LyricsCardTheme.allCases) { item in
                        let isSelected = theme == item
                        Button {
                            Haptics.light()
                            withAnimation(Motion.snappy) { theme = item }
                        } label: {
                            HStack(spacing: 8) {
                                Circle()
                                    .fill(LinearGradient(colors: item.swatchColors, startPoint: .topLeading, endPoint: .bottomTrailing))
                                    .frame(width: 20, height: 20)
                                    .overlay(Circle().stroke(Color.white.opacity(0.35), lineWidth: 1))
                                Text(item.title)
                                    .font(.ytp(13, .semibold))
                                    .foregroundStyle(isSelected ? .white : Theme.text)
                            }
                            .padding(.vertical, 8)
                            .padding(.horizontal, 12)
                            .background(Capsule().fill(isSelected ? Theme.accent.opacity(0.24) : Theme.bg2))
                            .overlay(Capsule().stroke(isSelected ? Theme.accent : Theme.line, lineWidth: isSelected ? 1.5 : 1))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    private var lyricSelectionSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Caption("Pick up to \(maxLines) lines")
                Spacer()
                Text("\(selectedIndices.count)/\(maxLines) selected")
                    .font(.ytp(12, .semibold))
                    .foregroundStyle(limitNotice ? Theme.warn : Theme.muted)
            }

            if loading {
                Spinner()
            } else if lines.isEmpty {
                Panel {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("No lyrics available for this track")
                            .font(.ytp(15, .semibold)).foregroundStyle(Theme.text)
                        MutedText("You can still share a styled track card or copy the song link above.")
                    }
                }
            } else {
                VStack(spacing: 6) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { idx, line in
                        let picked = selectedIndices.contains(idx)
                        Button {
                            toggleLine(idx)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: picked ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 18, weight: .semibold))
                                    .foregroundStyle(picked ? Theme.accent : Theme.muted.opacity(0.6))
                                Text(line)
                                    .font(.ytp(15, picked ? .semibold : .regular))
                                    .foregroundStyle(picked ? Theme.text : Theme.text.opacity(0.82))
                                    .multilineTextAlignment(.leading)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(.vertical, 10)
                            .padding(.horizontal, 12)
                            .background(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(picked ? Theme.accent.opacity(0.14) : Theme.bg2)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .stroke(picked ? Theme.accent.opacity(0.55) : Theme.line, lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private var shareBar: some View {
        HStack(spacing: 12) {
            Button {
                exportAndShare()
            } label: {
                HStack(spacing: 8) {
                    if exporting {
                        ProgressView().tint(.white)
                    } else {
                        Image(systemName: "square.and.arrow.up")
                    }
                    Text(exporting ? "Rendering…" : "Share Lyrics Card")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.pill(.primary))
            .disabled(exporting)
        }
        .padding(.horizontal, Metrics.page)
        .padding(.vertical, 10)
        .background(Theme.bg.opacity(0.95))
    }

    // MARK: - Logic

    private func toggleLine(_ idx: Int) {
        if selectedIndices.contains(idx) {
            selectedIndices.remove(idx)
            limitNotice = false
            Haptics.light()
        } else if selectedIndices.count < maxLines {
            selectedIndices.insert(idx)
            limitNotice = false
            Haptics.light()
        } else {
            limitNotice = true
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
        }
    }

    private func loadContent() async {
        loading = true
        async let loadedImage = loadArtwork()
        async let loadedLyrics = loadLyrics()

        let (img, lyrics) = await (loadedImage, loadedLyrics)
        artwork = img
        if let lyrics {
            let extracted: [String]
            if lyrics.isSynced {
                extracted = lyrics.lines
                    .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty && $0 != "♪" }
            } else {
                extracted = lyrics.plainText
                    .components(separatedBy: .newlines)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
            }
            lines = extracted
            if selectedIndices.isEmpty && !extracted.isEmpty {
                let start = min(max(0, initialLineIndex ?? 0), max(0, extracted.count - 1))
                let end = min(extracted.count, start + 2)
                selectedIndices = Set(start..<end)
            }
        } else {
            lines = []
        }
        loading = false
    }

    private func loadLyrics() async -> Lyrics? {
        if let initialLyrics { return initialLyrics }
        let service = AppEnvironment.shared.data.lyrics
        if case .found(let cached) = service.cached(track) { return cached }
        if case .found(let fetched) = await service.lyrics(for: track, allowYouTube: true) { return fetched }
        return nil
    }

    private func loadArtwork() async -> UIImage? {
        let resolver = AppEnvironment.shared.data.artwork
        var candidates: [String] = []
        if let cached = resolver.cachedCover(for: track) { candidates.append(cached) }
        if let better = await resolver.betterCover(for: track, priority: .high) { candidates.append(better) }
        if let thumb = track.thumbnail, !thumb.isEmpty { candidates.append(thumb) }

        for src in candidates {
            let url: URL? = if src.hasPrefix("http://") || src.hasPrefix("https://") {
                URL(string: src)
            } else {
                await resolver.url(for: src)
            }
            if let url, let img = await ImageCache.shared.image(for: url) {
                return img
            }
        }
        return nil
    }

    @MainActor
    private func exportAndShare() {
        exporting = true
        defer { exporting = false }

        let exportView = LyricsCardCanvas(
            track: track,
            artwork: artwork,
            lines: selectedLines,
            theme: theme,
            exportScale: true
        )
        .frame(width: 1080, height: 1350)

        let renderer = ImageRenderer(content: exportView)
        renderer.scale = 1.0
        renderer.proposedSize = ProposedViewSize(width: 1080, height: 1350)

        guard let rendered = renderer.uiImage else {
            ShareService.share(track: track)
            return
        }
        // Encode as lossless PNG so saved/shared cards remain crisp at 1080×1350.
        let pngImage = rendered.pngData().flatMap(UIImage.init(data:)) ?? rendered
        ShareService.presentShareSheet(items: [pngImage])
    }
}

/// The styled lyrics card itself. Scales cleanly between live preview width (~320 pt) and 1080×1350 export.
private struct LyricsCardCanvas: View {
    let track: Track
    let artwork: UIImage?
    let lines: [String]
    let theme: LyricsCardTheme
    let exportScale: Bool

    var body: some View {
        GeometryReader { geo in
            let s = geo.size.width / 1080.0
            ZStack {
                backgroundLayer(scale: s)

                VStack(alignment: .leading, spacing: 0) {
                    // Header: Artwork + Title & Artist
                    HStack(spacing: 36 * s) {
                        artworkThumb(size: 156 * s, radius: 28 * s)
                        VStack(alignment: .leading, spacing: 10 * s) {
                            Text(track.title)
                                .font(.system(size: 46 * s, weight: .bold))
                                .foregroundStyle(theme.primaryText)
                                .lineLimit(2)
                            Text(track.artist)
                                .font(.system(size: 34 * s, weight: .medium))
                                .foregroundStyle(theme.secondaryText)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }

                    Spacer(minLength: 48 * s)

                    // Quoted lyrics block
                    VStack(alignment: .leading, spacing: 28 * s) {
                        Text("“")
                            .font(.system(size: 112 * s, weight: .black, design: theme == .vinylCream ? .serif : .rounded))
                            .foregroundStyle(theme.accentColor.opacity(0.85))
                            .frame(height: 64 * s, alignment: .topLeading)

                        ForEach(Array(lines.prefix(4).enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(
                                    size: lyricFontSize(count: lines.count) * s,
                                    weight: .bold,
                                    design: theme == .vinylCream ? .serif : .default
                                ))
                                .foregroundStyle(theme.primaryText)
                                .lineSpacing(12 * s)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    Spacer(minLength: 48 * s)

                    // Footer: YTP Music watermark
                    HStack(spacing: 16 * s) {
                        ZStack {
                            Circle()
                                .fill(theme.accentColor.opacity(0.22))
                                .frame(width: 56 * s, height: 56 * s)
                            Image(systemName: "waveform")
                                .font(.system(size: 26 * s, weight: .bold))
                                .foregroundStyle(theme.accentColor)
                        }
                        VStack(alignment: .leading, spacing: 2 * s) {
                            Text("YTP Music")
                                .font(.system(size: 30 * s, weight: .bold))
                                .foregroundStyle(theme.primaryText.opacity(0.92))
                            if let album = track.album, !album.isEmpty {
                                Text(album)
                                    .font(.system(size: 22 * s, weight: .medium))
                                    .foregroundStyle(theme.secondaryText)
                                    .lineLimit(1)
                            }
                        }
                        Spacer()
                    }
                }
                .padding(84 * s)
            }
        }
    }

    private func lyricFontSize(count: Int) -> CGFloat {
        switch count {
        case 0...1: return 74
        case 2: return 66
        case 3: return 58
        default: return 52
        }
    }

    @ViewBuilder
    private func artworkThumb(size: CGFloat, radius: CGFloat) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(Color.black.opacity(0.25))
            if let artwork {
                Image(uiImage: artwork)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "music.note")
                    .font(.system(size: size * 0.4, weight: .bold))
                    .foregroundStyle(theme.secondaryText)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .shadow(color: .black.opacity(0.32), radius: size * 0.14, y: size * 0.06)
    }

    @ViewBuilder
    private func backgroundLayer(scale s: CGFloat) -> some View {
        switch theme {
        case .midnightCrimson:
            ZStack {
                LinearGradient(
                    colors: [Color(hex: 0x16070d), Color(hex: 0x4f1026), Color(hex: 0x0d0b10)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                RadialGradient(
                    colors: [Color(hex: 0xff4d6d).opacity(0.35), .clear],
                    center: .topTrailing,
                    startRadius: 20 * s,
                    endRadius: 720 * s
                )
            }

        case .albumGlow:
            ZStack {
                Color(hex: 0x121218)
                if let artwork {
                    Image(uiImage: artwork)
                        .resizable()
                        .scaledToFill()
                        .blur(radius: (exportScale ? 90 : 32))
                        .scaleEffect(1.25)
                        .saturation(1.35)
                } else {
                    LinearGradient(
                        colors: [Color(hex: 0x261d36), Color(hex: 0x5c2142), Color(hex: 0x111118)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                }
                LinearGradient(
                    colors: [Color.black.opacity(0.35), Color.black.opacity(0.68)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }

        case .obsidianGlass:
            ZStack {
                LinearGradient(
                    colors: [Color(hex: 0x080a10), Color(hex: 0x15192b), Color(hex: 0x0b0c12)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                RadialGradient(
                    colors: [Color(hex: 0x7c3aed).opacity(0.28), .clear],
                    center: .bottomLeading,
                    startRadius: 30 * s,
                    endRadius: 780 * s
                )
                RoundedRectangle(cornerRadius: 48 * s, style: .continuous)
                    .fill(Color.white.opacity(0.06))
                    .overlay(
                        RoundedRectangle(cornerRadius: 48 * s, style: .continuous)
                            .stroke(Color.white.opacity(0.16), lineWidth: 2 * s)
                    )
                    .padding(44 * s)
            }

        case .vinylCream:
            ZStack {
                LinearGradient(
                    colors: [Color(hex: 0xf7f2e7), Color(hex: 0xe9dec8)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                Circle()
                    .stroke(Color(hex: 0x1a1714).opacity(0.06), lineWidth: 28 * s)
                    .frame(width: 920 * s, height: 920 * s)
                    .offset(x: 420 * s, y: 420 * s)
            }

        case .neonDusk:
            ZStack {
                LinearGradient(
                    colors: [Color(hex: 0x120b2e), Color(hex: 0x451661), Color(hex: 0xa12559), Color(hex: 0x1a0e29)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                RadialGradient(
                    colors: [Color(hex: 0xff6ec7).opacity(0.34), .clear],
                    center: .topLeading,
                    startRadius: 20 * s,
                    endRadius: 680 * s
                )
            }
        }
    }
}
#endif
