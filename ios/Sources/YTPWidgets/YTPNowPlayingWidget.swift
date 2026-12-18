#if os(iOS)
import AppIntents
import SwiftUI
import UIKit
import WidgetKit
import YTPWidgetShared

struct NowPlayingEntry: TimelineEntry {
    let date: Date
    let state: WidgetNowPlayingState
    let artworkData: Data?
}

struct NowPlayingTimelineProvider: TimelineProvider {
    func placeholder(in context: Context) -> NowPlayingEntry {
        NowPlayingEntry(date: .now, state: .preview, artworkData: nil)
    }

    func getSnapshot(in context: Context, completion: @escaping (NowPlayingEntry) -> Void) {
        if let state = WidgetSharedStore.loadState(), !state.isEmpty {
            completion(NowPlayingEntry(date: .now, state: state, artworkData: WidgetSharedStore.loadArtworkData()))
        } else if context.isPreview {
            completion(NowPlayingEntry(date: .now, state: .preview, artworkData: nil))
        } else {
            completion(NowPlayingEntry(date: .now, state: .empty, artworkData: nil))
        }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<NowPlayingEntry>) -> Void) {
        let state = WidgetSharedStore.loadState() ?? .empty
        let artworkData = state.hasArtwork ? WidgetSharedStore.loadArtworkData() : nil
        let entry = NowPlayingEntry(date: .now, state: state, artworkData: artworkData)
        // Main app triggers WidgetCenter.shared.reloadAllTimelines() on state/track/artwork changes.
        completion(Timeline(entries: [entry], policy: .never))
    }
}

struct YTPNowPlayingWidget: Widget {
    static let kind = "com.ytp.music.widget.nowplaying"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: Self.kind, provider: NowPlayingTimelineProvider()) { entry in
            NowPlayingWidgetView(entry: entry)
        }
        .configurationDisplayName("Now Playing")
        .description("See what's playing on YTP Music and control playback from your Home Screen or Lock Screen.")
        .supportedFamilies([
            .systemSmall,
            .systemMedium,
            .accessoryCircular,
            .accessoryRectangular,
            .accessoryInline,
        ])
        .contentMarginsDisabled()
    }
}

// MARK: - Views

private struct NowPlayingWidgetView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.widgetRenderingMode) private var renderingMode

    let entry: NowPlayingEntry

    private var artworkImage: UIImage? {
        guard let data = entry.artworkData else { return nil }
        return UIImage(data: data)
    }

    private var accentRed: Color {
        Color(red: 0.90, green: 0.14, blue: 0.24)
    }

    var body: some View {
        Group {
            switch family {
            case .systemSmall:
                smallView
            case .systemMedium:
                mediumView
            case .accessoryCircular:
                circularView
            case .accessoryRectangular:
                rectangularView
            case .accessoryInline:
                inlineView
            default:
                smallView
            }
        }
        .widgetURL(WidgetDeepLinks.nowPlayingURL)
    }

    // MARK: Home Screen Small

    private var smallView: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top) {
                artworkThumb(size: 46, cornerRadius: 10)
                Spacer(minLength: 4)
                statusPill(compact: true)
            }

            Spacer(minLength: 0)

            VStack(alignment: .leading, spacing: 2) {
                Text(entry.state.displayTitle)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                Text(entry.state.displaySubtitle)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.72))
                    .lineLimit(1)
            }

            HStack(spacing: 8) {
                Button(intent: TogglePlaybackYTPIntent()) {
                    HStack(spacing: 5) {
                        Image(systemName: entry.state.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 12, weight: .bold))
                        Text(entry.state.isPlaying ? "Pause" : "Play")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 28)
                    .background(accentRed.opacity(renderingMode == .fullColor ? 0.92 : 0.35), in: Capsule())
                }
                .buttonStyle(.plain)

                Button(intent: NextTrackYTPIntent()) {
                    Image(systemName: "forward.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 30, height: 28)
                        .background(.white.opacity(0.16), in: Circle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(13)
        .containerBackground(for: .widget) {
            widgetBackground
        }
    }

    // MARK: Home Screen Medium

    private var mediumView: some View {
        HStack(spacing: 14) {
            artworkThumb(size: 112, cornerRadius: 14)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    statusPill(compact: false)
                    if let source = entry.state.sourceLabel, !source.isEmpty {
                        Text(source)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.75))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.white.opacity(0.12), in: Capsule())
                    }
                    Spacer(minLength: 0)
                    if let pos = entry.state.queuePositionLabel {
                        Text(pos)
                            .font(.system(size: 10, weight: .medium, design: .rounded))
                            .foregroundStyle(.white.opacity(0.55))
                    }
                }

                Spacer(minLength: 0)

                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.state.displayTitle)
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                    Text(entry.state.displaySubtitle)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.74))
                        .lineLimit(1)
                }

                Spacer(minLength: 0)

                HStack(spacing: 10) {
                    Button(intent: PreviousTrackYTPIntent()) {
                        Image(systemName: "backward.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 32)
                            .background(.white.opacity(0.14), in: Circle())
                    }
                    .buttonStyle(.plain)

                    Button(intent: TogglePlaybackYTPIntent()) {
                        HStack(spacing: 6) {
                            Image(systemName: entry.state.isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 13, weight: .bold))
                            Text(entry.state.isPlaying ? "Pause" : "Play")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 32)
                        .background(accentRed.opacity(renderingMode == .fullColor ? 0.94 : 0.35), in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button(intent: NextTrackYTPIntent()) {
                        Image(systemName: "forward.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 32)
                            .background(.white.opacity(0.14), in: Circle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(14)
        .containerBackground(for: .widget) {
            widgetBackground
        }
    }

    // MARK: Lock Screen Accessory Widgets

    private var circularView: some View {
        Button(intent: TogglePlaybackYTPIntent()) {
            ZStack {
                AccessoryWidgetBackground()
                VStack(spacing: 1) {
                    Image(systemName: entry.state.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 20, weight: .bold))
                        .widgetAccentable()
                    Text("YTP")
                        .font(.system(size: 8, weight: .bold, design: .rounded))
                        .opacity(0.8)
                }
            }
        }
        .buttonStyle(.plain)
        .containerBackground(for: .widget) { Color.clear }
    }

    private var rectangularView: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Image(systemName: entry.state.isPlaying ? "waveform" : "music.note")
                        .font(.system(size: 10, weight: .semibold))
                        .widgetAccentable()
                    Text(entry.state.isPlaying ? "PLAYING" : "YTP MUSIC")
                        .font(.system(size: 9, weight: .bold))
                        .opacity(0.78)
                }
                Text(entry.state.displayTitle)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                Text(entry.state.displaySubtitle)
                    .font(.system(size: 11))
                    .opacity(0.75)
                    .lineLimit(1)
            }
            Spacer(minLength: 2)
            Button(intent: TogglePlaybackYTPIntent()) {
                Image(systemName: entry.state.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 26))
                    .widgetAccentable()
            }
            .buttonStyle(.plain)
        }
        .containerBackground(for: .widget) { Color.clear }
    }

    private var inlineView: some View {
        let labelText: String = {
            if entry.state.isEmpty { return "YTP Music" }
            let artist = entry.state.artist.trimmingCharacters(in: .whitespacesAndNewlines)
            return artist.isEmpty ? entry.state.title : "\(entry.state.title) · \(artist)"
        }()
        return Label(labelText, systemImage: entry.state.isPlaying ? "waveform" : "music.note")
            .containerBackground(for: .widget) { Color.clear }
    }

    // MARK: Shared Subviews

    @ViewBuilder
    private func artworkThumb(size: CGFloat, cornerRadius: CGFloat) -> some View {
        if let image = artworkImage {
            Image(uiImage: image)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .stroke(.white.opacity(0.14), lineWidth: 0.75)
                )
        } else {
            ZStack {
                LinearGradient(
                    colors: [accentRed.opacity(0.95), Color(red: 0.36, green: 0.06, blue: 0.14)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                Image(systemName: "play.circle.fill")
                    .font(.system(size: size * 0.44, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))
            }
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(.white.opacity(0.14), lineWidth: 0.75)
            )
        }
    }

    private func statusPill(compact: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: entry.state.isPlaying ? "waveform" : "music.note")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(entry.state.isPlaying ? accentRed : .white.opacity(0.75))
            if !compact {
                Text(entry.state.isPlaying ? "Playing" : "YTP Music")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
            }
        }
        .padding(.horizontal, compact ? 6 : 8)
        .padding(.vertical, 3)
        .background(.white.opacity(0.12), in: Capsule())
    }

    @ViewBuilder
    private var widgetBackground: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.14, green: 0.08, blue: 0.10),
                    Color(red: 0.07, green: 0.07, blue: 0.09),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            if renderingMode == .fullColor, let image = artworkImage {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .blur(radius: 26)
                    .scaleEffect(1.25)
                    .opacity(0.45)
                LinearGradient(
                    colors: [.black.opacity(0.35), .black.opacity(0.78)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
        }
    }
}
#endif
