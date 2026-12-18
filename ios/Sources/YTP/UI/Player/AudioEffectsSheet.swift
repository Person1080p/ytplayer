#if os(iOS)
import SwiftUI
import YTPCore

/// Audio effects sheet: playback speed, loudness normalization (Sound Check), 6-band equalizer,
/// mono downmix, and L–R stereo balance. Persists live via `AppModel.updateDevice`.
struct AudioEffectsSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    private static let speedPresets: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0]

    private var device: DevicePrefs { model.status.device }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    speedPanel
                    loudnessPanel
                    equalizerPanel
                    channelsPanel
                }
                .padding(.horizontal, Metrics.page)
                .padding(.top, 12)
                .padding(.bottom, 28)
            }
            .sheetListBackground()
            .navigationTitle("Audio Effects")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .ytpSheetBackground()
    }

    // MARK: - Playback Speed

    private var speedPanel: some View {
        Panel {
            HStack {
                SectionTitle("Playback Speed")
                Spacer()
                Text(Self.formatSpeed(device.playbackSpeed))
                    .font(.ytp(14, .semibold))
                    .monospacedDigit()
                    .foregroundStyle(abs(device.playbackSpeed - 1.0) > 0.01 ? Theme.accent : Theme.muted)
                if abs(device.playbackSpeed - 1.0) > 0.01 {
                    Button("Reset") {
                        Haptics.light()
                        model.updateDevice { $0.playbackSpeed = 1.0 }
                    }
                    .buttonStyle(.pill(.ghost, small: true))
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                GlassGroup(spacing: 8) {
                    HStack(spacing: 8) {
                        ForEach(Self.speedPresets, id: \.self) { preset in
                            let selected = abs(device.playbackSpeed - preset) < 0.015
                            Button {
                                Haptics.light()
                                model.updateDevice { $0.playbackSpeed = preset }
                            } label: {
                                GlassChip(Self.formatSpeed(preset), selected: selected)
                            }
                            .buttonStyle(.pressScale)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            HStack(spacing: 10) {
                Text("0.5×").font(.ytp(12, .medium)).foregroundStyle(Theme.muted).monospacedDigit()
                Slider(
                    value: Binding(
                        get: { device.playbackSpeed },
                        set: { val in
                            let snapped = (val * 20).rounded() / 20
                            model.updateDevice { $0.playbackSpeed = snapped }
                        }
                    ),
                    in: 0.5...2.0,
                    step: 0.05
                )
                .tint(Theme.accent)
                .accessibilityLabel("Playback speed")
                .accessibilityValue(Self.formatSpeed(device.playbackSpeed))
                Text("2.0×").font(.ytp(12, .medium)).foregroundStyle(Theme.muted).monospacedDigit()
            }
        }
    }

    // MARK: - Loudness Normalization

    private var loudnessPanel: some View {
        Panel("Loudness Normalization") {
            SwitchRow(
                label: "Sound Check (ReplayGain)",
                isOn: Binding(
                    get: { device.loudnessNormalization },
                    set: { on in
                        Haptics.light()
                        model.updateDevice { $0.loudnessNormalization = on }
                    }
                )
            )
            MutedText("Automatically balances track volume to a consistent -14 LUFS level with soft peak limiting so boosted tracks never clip.")
        }
    }

    // MARK: - 6-Band Equalizer

    private var equalizerPanel: some View {
        let bands = EQPreset.clampedBands(device.eqBands)
        return Panel {
            HStack {
                SectionTitle("Equalizer")
                Spacer()
                if device.eqPreset != .flat || bands.contains(where: { abs($0) >= 0.05 }) {
                    Button("Reset") {
                        Haptics.light()
                        model.updateDevice {
                            $0.eqPreset = .flat
                            $0.eqBands = EQPreset.flat.defaultBands
                        }
                    }
                    .buttonStyle(.pill(.ghost, small: true))
                }
            }

            SwitchRow(
                label: "6-Band Equalizer",
                isOn: Binding(
                    get: { device.eqEnabled },
                    set: { on in
                        Haptics.light()
                        model.updateDevice { $0.eqEnabled = on }
                    }
                )
            )

            ScrollView(.horizontal, showsIndicators: false) {
                GlassGroup(spacing: 8) {
                    HStack(spacing: 8) {
                        ForEach(EQPreset.allCases) { preset in
                            let selected = device.eqPreset == preset
                            Button {
                                Haptics.light()
                                model.updateDevice {
                                    $0.eqPreset = preset
                                    if preset != .custom {
                                        $0.eqBands = preset.defaultBands
                                    }
                                    if preset != .flat {
                                        $0.eqEnabled = true
                                    }
                                }
                            } label: {
                                GlassChip(preset.displayName, selected: selected)
                            }
                            .buttonStyle(.pressScale)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            VStack(spacing: 8) {
                HStack(spacing: 6) {
                    ForEach(0..<EQPreset.frequencies.count, id: \.self) { index in
                        EQBandSlider(
                            label: EQPreset.frequencyLabels[index],
                            value: Binding(
                                get: { bands[index] },
                                set: { newVal in
                                    model.updateDevice {
                                        var updated = EQPreset.clampedBands($0.eqBands)
                                        updated[index] = newVal
                                        $0.eqBands = updated
                                        $0.eqPreset = .custom
                                        $0.eqEnabled = true
                                    }
                                }
                            ),
                            enabled: device.eqEnabled
                        )
                    }
                }
                .padding(.vertical, 8)
                .padding(.horizontal, 6)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.bg3.opacity(0.65)))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Theme.line, lineWidth: 1))

                MutedText("Drag a band to adjust (-12 dB to +12 dB). Double-tap a band to reset it to 0 dB.", size: 12)
            }
            .opacity(device.eqEnabled ? 1.0 : 0.45)
        }
    }

    // MARK: - Mono & Stereo Balance

    private var channelsPanel: some View {
        Panel("Channels & Balance") {
            SwitchRow(
                label: "Mono Audio",
                isOn: Binding(
                    get: { device.monoAudio },
                    set: { on in
                        Haptics.light()
                        model.updateDevice { $0.monoAudio = on }
                    }
                )
            )
            MutedText("Combines left and right channels equally—useful when listening with a single earbud.")

            Divider().overlay(Theme.line).padding(.vertical, 4)

            HStack {
                Text("Stereo Balance")
                    .font(.ytp(15, .medium))
                    .foregroundStyle(Theme.text)
                Spacer()
                Button {
                    Haptics.light()
                    model.updateDevice { $0.stereoBalance = 0.0 }
                } label: {
                    Text(Self.formatBalance(device.stereoBalance))
                        .font(.ytp(13, .semibold))
                        .monospacedDigit()
                        .foregroundStyle(abs(device.stereoBalance) > 0.01 ? Theme.accent : Theme.muted)
                        .padding(.vertical, 3)
                        .padding(.horizontal, 10)
                        .background(Capsule().fill(Theme.bg3))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Center stereo balance")
            }

            HStack(spacing: 10) {
                Text("L").font(.ytp(13, .bold)).foregroundStyle(Theme.muted).frame(width: 16)
                Slider(
                    value: Binding(
                        get: { device.stereoBalance },
                        set: { val in
                            let snapped = abs(val) < 0.04 ? 0.0 : (val * 20).rounded() / 20
                            model.updateDevice { $0.stereoBalance = snapped }
                        }
                    ),
                    in: -1.0...1.0,
                    step: 0.05
                )
                .tint(Theme.accent)
                .accessibilityLabel("Stereo balance")
                .accessibilityValue(Self.formatBalance(device.stereoBalance))
                Text("R").font(.ytp(13, .bold)).foregroundStyle(Theme.muted).frame(width: 16)
            }

            HStack {
                Text("Left").font(.ytp(11)).foregroundStyle(Theme.muted)
                Spacer()
                Button("Tap to center") {
                    Haptics.light()
                    model.updateDevice { $0.stereoBalance = 0.0 }
                }
                .font(.ytp(11, .semibold))
                .foregroundStyle(abs(device.stereoBalance) > 0.01 ? Theme.accent : Theme.muted)
                .buttonStyle(.plain)
                Spacer()
                Text("Right").font(.ytp(11)).foregroundStyle(Theme.muted)
            }
        }
    }

    // MARK: - Formatters

    private static func formatSpeed(_ speed: Double) -> String {
        if abs(speed.rounded() - speed) < 0.005 {
            return String(format: "%.1f×", speed)
        }
        if abs((speed * 10).rounded() - (speed * 10)) < 0.05 {
            return String(format: "%.1f×", speed)
        }
        return String(format: "%.2f×", speed)
    }

    private static func formatBalance(_ balance: Double) -> String {
        if abs(balance) < 0.01 { return "Center" }
        let pct = Int((abs(balance) * 100).rounded())
        return balance < 0 ? "L \(pct)%" : "R \(pct)%"
    }
}

// MARK: - Vertical EQ Band Slider

private struct EQBandSlider: View {
    let label: String
    @Binding var value: Double
    let enabled: Bool

    private let minDb: Double = -12
    private let maxDb: Double = 12
    private let trackHeight: CGFloat = 152
    private let thumbSize: CGFloat = 20

    var body: some View {
        VStack(spacing: 6) {
            Text(formattedDb)
                .font(.ytp(11, .semibold))
                .monospacedDigit()
                .foregroundStyle(abs(value) >= 0.05 && enabled ? Theme.accent : Theme.muted)
                .frame(height: 16)

            GeometryReader { geo in
                let h = max(1, geo.size.height - thumbSize)
                let normalized = CGFloat((value - minDb) / (maxDb - minDb)) // 0 bottom .. 1 top
                let thumbY = (1 - normalized) * h + thumbSize / 2
                let midY = geo.size.height / 2
                let fillTop = min(midY, thumbY)
                let fillHeight = abs(thumbY - midY)

                ZStack {
                    // Track rail
                    Capsule()
                        .fill(Theme.line)
                        .frame(width: 4, height: geo.size.height)

                    // Center 0 dB notch
                    Capsule()
                        .fill(Theme.muted.opacity(0.6))
                        .frame(width: 14, height: 1.5)
                        .position(x: geo.size.width / 2, y: midY)

                    // Active fill from 0 dB to thumb
                    Capsule()
                        .fill(enabled ? Theme.accent : Theme.muted)
                        .frame(width: 4, height: max(2, fillHeight))
                        .position(x: geo.size.width / 2, y: fillTop + fillHeight / 2)

                    // Thumb
                    Circle()
                        .fill(Theme.text)
                        .overlay(Circle().stroke(enabled ? Theme.accent : Theme.line, lineWidth: 2))
                        .shadow(color: .black.opacity(0.35), radius: 4, y: 2)
                        .frame(width: thumbSize, height: thumbSize)
                        .position(x: geo.size.width / 2, y: thumbY)
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { drag in
                            let clampedY = min(geo.size.height - thumbSize / 2, max(thumbSize / 2, drag.location.y))
                            let ratio = 1.0 - Double((clampedY - thumbSize / 2) / h)
                            let raw = minDb + ratio * (maxDb - minDb)
                            // Snap lightly near 0 dB for effortless flat alignment.
                            let snapped = abs(raw) < 0.4 ? 0.0 : (raw * 2).rounded() / 2
                            if abs(snapped - value) >= 0.01 {
                                value = min(maxDb, max(minDb, snapped))
                            }
                        }
                )
                .onTapGesture(count: 2) {
                    Haptics.light()
                    value = 0.0
                }
            }
            .frame(height: trackHeight)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(label) Hz band")
            .accessibilityValue("\(formattedDb) decibels")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: value = min(maxDb, value + 1.0)
                case .decrement: value = max(minDb, value - 1.0)
                @unknown default: break
                }
            }

            Text(label)
                .font(.ytp(11, .medium))
                .foregroundStyle(Theme.muted)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
    }

    private var formattedDb: String {
        if abs(value) < 0.05 { return "0" }
        let sign = value > 0 ? "+" : ""
        if abs(value.rounded() - value) < 0.05 {
            return "\(sign)\(Int(value.rounded()))"
        }
        return String(format: "%@%.1f", sign, value)
    }
}
#endif
