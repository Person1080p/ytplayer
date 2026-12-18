#if os(iOS)
import SwiftUI
import YTPCore

/// Sleep timer sheet: Off, 5–90 minute countdown presets, End of current track,
/// plus a live countdown banner with "+5 min" and "Cancel timer" actions when active.
struct SleepTimerSheet: View {
    let timer: SleepTimerController
    @Environment(\.dismiss) private var dismiss

    private static let minutePresets: [Int] = [5, 10, 15, 30, 45, 60, 90]

    init(timer: SleepTimerController) {
        self.timer = timer
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if timer.isActive {
                        activeBanner
                    }

                    VStack(spacing: 0) {
                        presetRow(
                            title: "Off",
                            icon: "moon",
                            selected: timer.mode == .off
                        ) {
                            Haptics.light()
                            timer.cancel()
                            dismiss()
                        }

                        rowDivider

                        ForEach(Self.minutePresets, id: \.self) { minutes in
                            presetRow(
                                title: Self.presetLabel(minutes),
                                icon: "timer",
                                selected: false
                            ) {
                                Haptics.light()
                                timer.set(minutes: minutes)
                                dismiss()
                            }
                            rowDivider
                        }

                        presetRow(
                            title: "End of current track",
                            icon: "music.note",
                            selected: timer.mode == .endOfTrack
                        ) {
                            Haptics.light()
                            timer.setEndOfTrack()
                            dismiss()
                        }
                    }
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.bg2))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Theme.line, lineWidth: 1))
                }
                .padding(.horizontal, Metrics.page)
                .padding(.top, 12)
                .padding(.bottom, 28)
            }
            .sheetListBackground()
            .navigationTitle("Sleep Timer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .ytpSheetBackground()
    }

    // MARK: - Active Banner

    private var activeBanner: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: "moon.zzz.fill")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 42, height: 42)
                    .background(Circle().fill(Theme.accent.opacity(0.16)))

                VStack(alignment: .leading, spacing: 2) {
                    Text(timer.remainingText ?? "Active")
                        .font(.ytp(22, .bold))
                        .monospacedDigit()
                        .foregroundStyle(Theme.text)
                    Text(activeSubtitle)
                        .font(.ytp(13))
                        .foregroundStyle(Theme.muted)
                }
                Spacer(minLength: 0)
            }

            HStack(spacing: 10) {
                Button {
                    Haptics.light()
                    timer.extend(minutes: 5)
                } label: {
                    Label("+5 min", systemImage: "plus.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.pill(.ghost, small: true))

                Button {
                    Haptics.light()
                    timer.cancel()
                } label: {
                    Text("Cancel timer")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.pill(.danger, small: true))
            }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.accent.opacity(0.10)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Theme.accent.opacity(0.32), lineWidth: 1))
    }

    private var activeSubtitle: String {
        switch timer.mode {
        case .countdown:
            return "Audio fades out smoothly over the final 10 seconds"
        case .endOfTrack:
            return "Playback will pause when this song finishes"
        case .off:
            return ""
        }
    }

    // MARK: - Rows

    private func presetRow(title: String, icon: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(selected ? Theme.accent : Theme.muted)
                    .frame(width: 24)
                Text(title)
                    .font(.ytp(15, selected ? .semibold : .regular))
                    .foregroundStyle(selected ? Theme.accent : Theme.text)
                Spacer()
                if selected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(Theme.accent)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var rowDivider: some View {
        Divider()
            .overlay(Theme.line)
            .padding(.leading, 52)
    }

    private static func presetLabel(_ minutes: Int) -> String {
        if minutes == 60 { return "1 hour" }
        if minutes == 90 { return "1 hour 30 min" }
        return "\(minutes) minutes"
    }
}
#endif
