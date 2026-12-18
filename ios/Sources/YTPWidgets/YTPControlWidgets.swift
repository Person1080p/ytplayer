#if os(iOS)
import AppIntents
import SwiftUI
import WidgetKit
import YTPWidgetShared

@available(iOS 18.0, *)
struct YTPPlaybackControlValue: Sendable {
    let isPlaying: Bool
    let title: String
    let artist: String
}

@available(iOS 18.0, *)
struct YTPPlaybackControlProvider: ControlValueProvider {
    var previewValue: YTPPlaybackControlValue {
        YTPPlaybackControlValue(isPlaying: true, title: "Oblivion", artist: "Grimes")
    }

    func currentValue() async throws -> YTPPlaybackControlValue {
        let state = WidgetSharedStore.loadState() ?? .empty
        return YTPPlaybackControlValue(
            isPlaying: state.isPlaying,
            title: state.displayTitle,
            artist: state.displaySubtitle
        )
    }
}

/// Control Center / Lock Screen action button / Action Button toggle for YTP Music playback.
@available(iOS 18.0, *)
struct YTPPlayPauseControl: ControlWidget {
    static let kind = "com.ytp.music.control.playpause"

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind, provider: YTPPlaybackControlProvider()) { value in
            ControlWidgetToggle(
                value.title,
                isOn: value.isPlaying,
                action: SetPlayingYTPIntent()
            ) { isOn in
                Label(isOn ? "Playing" : "Paused", systemImage: isOn ? "pause.fill" : "play.fill")
            }
            .tint(.red)
        }
        .displayName("Play / Pause YTP Music")
        .description("Toggle YTP Music playback directly from Control Center or the Lock Screen.")
    }
}

/// Control Center button that skips to the next song in YTP Music.
@available(iOS 18.0, *)
struct YTPNextTrackControl: ControlWidget {
    static let kind = "com.ytp.music.control.next"

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind) {
            ControlWidgetButton(action: NextTrackYTPIntent()) {
                Label("Next Song", systemImage: "forward.fill")
            }
            .tint(.red)
        }
        .displayName("Next Song")
        .description("Skip to the next song in YTP Music.")
    }
}

/// Control Center button that restarts or goes back to the previous song in YTP Music.
@available(iOS 18.0, *)
struct YTPPreviousTrackControl: ControlWidget {
    static let kind = "com.ytp.music.control.previous"

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind) {
            ControlWidgetButton(action: PreviousTrackYTPIntent()) {
                Label("Previous Song", systemImage: "backward.fill")
            }
            .tint(.red)
        }
        .displayName("Previous Song")
        .description("Go back to the previous song in YTP Music.")
    }
}
#endif
