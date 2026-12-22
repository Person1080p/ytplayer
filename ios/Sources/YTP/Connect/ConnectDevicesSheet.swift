#if os(iOS)
import SwiftUI
import UIKit
import YTPCore

/// Spotify Connect–style device picker sheet showing this device and all live connected YTP devices,
/// with instant remote playback controls and one-tap Transfer Here / Hand Off.
struct ConnectDevicesSheet: View {
    @Environment(PlayerEngine.self) private var player
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var connect = RemoteConnectService.shared
    @State private var scrubbingPositions: [String: Double] = [:]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    thisDeviceCard
                    connectedDevicesSection
                }
                .padding(.horizontal, Metrics.page)
                .padding(.vertical, 12)
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("Connect to a Device")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await connect.refreshDevices() }
                    } label: {
                        if connect.isLoading {
                            ProgressView().tint(Theme.accent)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .accessibilityLabel("Refresh devices")
                }
            }
            .task {
                connect.start()
                await connect.refreshDevices()
            }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - Current Device

    private var thisDeviceCard: some View {
        let track = player.queue.current?.track
        let playing = player.snapshot.playing
        let isPad = UIDevice.current.userInterfaceIdiom == .pad

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(Theme.accent.opacity(0.18))
                        .frame(width: 46, height: 46)
                    Image(systemName: isPad ? "ipad" : "iphone")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(isPad ? "This iPad" : "This iPhone")
                            .font(.ytp(16, .bold))
                            .foregroundStyle(Theme.text)
                        if playing {
                            HStack(spacing: 4) {
                                Image(systemName: "waveform")
                                    .font(.system(size: 10, weight: .bold))
                                Text("Listening")
                                    .font(.ytp(11, .bold))
                            }
                            .foregroundStyle(Theme.ok)
                            .padding(.vertical, 2)
                            .padding(.horizontal, 8)
                            .background(Capsule().fill(Theme.ok.opacity(0.18)))
                        }
                    }
                    Text(connect.localDeviceName)
                        .font(.ytp(12, .medium))
                        .foregroundStyle(Theme.muted)
                }
                Spacer()
            }

            if let track {
                HStack(spacing: 10) {
                    CoverView(src: track.thumbnail, size: 40, videoId: track.videoId, radius: 6, track: track)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(track.title)
                            .font(.ytp(14, .semibold))
                            .foregroundStyle(Theme.text)
                            .lineLimit(1)
                        Text(track.artist)
                            .font(.ytp(12))
                            .foregroundStyle(Theme.muted)
                            .lineLimit(1)
                    }
                    Spacer()
                    Text("\(Format.time(player.snapshot.position)) / \(Format.time(player.snapshot.duration))")
                        .font(.ytp(11).monospacedDigit())
                        .foregroundStyle(Theme.muted)
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 10).fill(Theme.bg3.opacity(0.75)))
            }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Theme.bg2))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(playing ? Theme.accent.opacity(0.55) : Theme.line, lineWidth: 1.2)
        )
    }

    // MARK: - Remote Devices

    @ViewBuilder
    private var connectedDevicesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Caption("Other Devices")
                Spacer()
                if connect.isConfigured {
                    HStack(spacing: 5) {
                        StatusDot(kind: connect.isConnected ? .ok : .warn)
                        Text(connect.isConnected ? "Live" : "Reconnecting")
                            .font(.ytp(11, .medium))
                            .foregroundStyle(Theme.muted)
                    }
                }
            }

            if !connect.isConfigured {
                Panel("Connect your YTP server") {
                    MutedText("Live device handoff syncs over your YTP server. Set up your server address in Settings → Server Sync to see your Web UI, Mac, and other phones here.")
                    Button("Open Settings") {
                        dismiss()
                        model.tab = .settings
                    }
                    .buttonStyle(.pill(.primary, small: true))
                }
            } else if connect.otherDevices.isEmpty {
                Panel {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            Image(systemName: "hifispeaker.2")
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundStyle(Theme.muted)
                            Text("No other devices online")
                                .font(.ytp(15, .semibold))
                                .foregroundStyle(Theme.text)
                        }
                        MutedText("Open YTP Music in your browser, Mac, or another phone connected to the same server and it will appear here automatically.")
                        if let err = connect.lastError {
                            ErrorLine(err)
                        }
                    }
                }
            } else {
                VStack(spacing: 12) {
                    ForEach(connect.otherDevices) { device in
                        remoteDeviceCard(device)
                    }
                }
            }
        }
    }

    private func remoteDeviceCard(_ device: RemoteDeviceState) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Theme.bg3)
                        .frame(width: 44, height: 44)
                    Image(systemName: platformSymbol(device.platform))
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(device.isPlaying ? Theme.accent : Theme.text)
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(device.name)
                            .font(.ytp(15, .semibold))
                            .foregroundStyle(Theme.text)
                            .lineLimit(1)
                        StatusDot(kind: device.isPlaying ? .ok : .off)
                    }
                    if let track = device.track {
                        Text("\(track.title) — \(track.artist)")
                            .font(.ytp(13))
                            .foregroundStyle(Theme.muted)
                            .lineLimit(1)
                    } else {
                        Text("\(platformLabel(device.platform)) · Idle")
                            .font(.ytp(13))
                            .foregroundStyle(Theme.muted)
                    }
                }
                Spacer(minLength: 0)
                if device.duration > 0 {
                    Text(Format.time(device.position))
                        .font(.ytp(11).monospacedDigit())
                        .foregroundStyle(Theme.muted)
                }
            }

            if device.duration > 0 {
                let pos = scrubbingPositions[device.deviceId] ?? device.position
                let dur = max(1, device.duration)
                HStack(spacing: 8) {
                    Text(Format.time(pos))
                        .font(.ytp(11).monospacedDigit())
                        .foregroundStyle(Theme.muted)
                        .frame(width: 38, alignment: .trailing)
                    Slider(
                        value: Binding(
                            get: { min(max(0, pos), dur) },
                            set: { scrubbingPositions[device.deviceId] = $0 }
                        ),
                        in: 0...dur,
                        onEditingChanged: { editing in
                            if !editing, let target = scrubbingPositions.removeValue(forKey: device.deviceId) {
                                Task { _ = await connect.sendCommand(to: device.deviceId, command: "seek", position: target) }
                            }
                        }
                    )
                    .tint(Theme.accent)
                    .accessibilityLabel("Seek on \(device.name)")
                    Text(Format.time(dur))
                        .font(.ytp(11).monospacedDigit())
                        .foregroundStyle(Theme.muted)
                        .frame(width: 38, alignment: .leading)
                }
            }

            // Remote transport controls
            HStack(spacing: 6) {
                remoteTransportButton("backward.fill", label: "Previous") {
                    Task { _ = await connect.sendCommand(to: device.deviceId, command: "previous") }
                }
                remoteTransportButton(device.isPlaying ? "pause.fill" : "play.fill", label: device.isPlaying ? "Pause" : "Play") {
                    Task { _ = await connect.sendCommand(to: device.deviceId, command: device.isPlaying ? "pause" : "play") }
                }
                remoteTransportButton("forward.fill", label: "Next") {
                    Task { _ = await connect.sendCommand(to: device.deviceId, command: "next") }
                }

                Spacer(minLength: 4)

                Button {
                    Haptics.light()
                    Task { await connect.transferPlaybackHere(from: device) }
                } label: {
                    Label("Transfer Here", systemImage: "iphone.and.arrow.forward")
                }
                .buttonStyle(.pill(.ghost, small: true))
                .disabled(device.track == nil && device.queueCount == 0)

                Button {
                    Haptics.light()
                    Task { await connect.handOffPlayback(to: device) }
                } label: {
                    Label("Hand Off", systemImage: "arrow.up.forward.app")
                }
                .buttonStyle(.pill(.primary, small: true))
                .disabled(player.queue.current == nil)
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Theme.bg2))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(device.isPlaying ? Theme.ok.opacity(0.45) : Theme.line, lineWidth: 1)
        )
    }

    private func remoteTransportButton(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button {
            Haptics.light()
            action()
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.text)
                .frame(width: 34, height: 34)
                .background(Circle().fill(Theme.bg3))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func platformSymbol(_ platform: String) -> String {
        switch platform.lowercased() {
        case "web": return "globe"
        case "macos", "mac": return "laptopcomputer"
        case "ipados", "ipad": return "ipad"
        case "watchos", "watch": return "applewatch"
        default: return "iphone"
        }
    }

    private func platformLabel(_ platform: String) -> String {
        switch platform.lowercased() {
        case "web": return "Web Player"
        case "macos", "mac": return "Mac"
        case "ipados", "ipad": return "iPad"
        case "watchos", "watch": return "Apple Watch"
        default: return "iPhone"
        }
    }
}
#endif
