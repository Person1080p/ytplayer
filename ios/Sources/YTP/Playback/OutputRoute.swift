#if os(iOS)
import AVFoundation
import AVKit
import SwiftUI
import UIKit

/// Where the phone's own audio goes: the AirPlay / Bluetooth / wired / car route, for the Now Playing caption and
/// the output button's tint. Follows `AVAudioSession.routeChangeNotification`.
@MainActor
@Observable
final class AudioRouteMonitor {
    static let shared = AudioRouteMonitor()

    /// The output's name ("Living Room", "AirPods Pro", "Kitchen + Bedroom"); nil on the phone's own speaker.
    private(set) var externalName: String?
    private(set) var isAirPlay = false
    @ObservationIgnored private var observer: NSObjectProtocol?

    private init() {
        refresh()
        observer = NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil,
                                                          queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    func refresh() {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        let external = outputs.filter { $0.portType != .builtInSpeaker && $0.portType != .builtInReceiver }
        let names = external.map(\.portName).filter { !$0.isEmpty }
        let name = names.isEmpty ? nil : names.count <= 2 ? names.joined(separator: " + ") : "\(names[0]) + \(names.count - 1) more"
        if name != externalName { externalName = name }
        let airPlay = external.contains { $0.portType == .airPlay }
        if airPlay != isAirPlay { isAirPlay = airPlay }
    }
}

/// The system AirPlay / Bluetooth route picker, invisible: laid over a control of ours, it takes the tap and shows
/// the system sheet (long-form audio routes: HomePod, Apple TV, AirPlay 2 speakers, multi-room).
struct SystemRoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let v = AVRoutePickerView()
        v.prioritizesVideoDevices = false
        v.tintColor = .clear
        v.activeTintColor = .clear
        v.backgroundColor = .clear
        v.accessibilityLabel = "AirPlay and Bluetooth"
        return v
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

/// The output button (Now Playing header): a glass circle with the AirPlay glyph, accent-tinted while the audio
/// plays elsewhere. With Google Cast in the build it opens the output picker (AirPlay + Cast devices); without it
/// it is the system AirPlay picker itself.
struct OutputRouteButton: View {
    var diameter: CGFloat = 40
    @Environment(PlayerEngine.self) private var player
    @State private var picker = false

    var body: some View {
        let cast = player.cast
        let route = AudioRouteMonitor.shared
        let active = cast.isCasting || route.externalName != nil
        if cast.available {
            Button { picker = true } label: { glyph(active: active, casting: cast.isCasting) }
                .buttonStyle(.glassCircle(diameter, style: .clear))
                .accessibilityLabel("Play on")
                .accessibilityValue(cast.deviceName ?? route.externalName ?? "This iPhone")
                .sheet(isPresented: $picker) {
                    OutputPickerSheet()
                        .presentationDetents([.medium, .large])
                        .presentationDragIndicator(.visible)
                        .ytpSheetBackground()
                }
        } else {
            glyph(active: active, casting: false)
                .foregroundStyle(Theme.text)
                .frame(width: diameter, height: diameter)
                .glassSurface(Circle(), style: .clear, interactive: true)
                .overlay { SystemRoutePicker() }
                .accessibilityElement(children: .contain)
        }
    }

    private func glyph(active: Bool, casting: Bool) -> some View {
        Image(systemName: casting ? "tv.fill" : "airplayaudio")
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(active ? Theme.accent : Theme.text)
            .contentTransition(.symbolEffect(.replace))
    }
}

/// "Playing on Living Room" under the Now Playing caption, when the audio isn't on the phone's speaker.
struct NowPlayingRouteCaption: View {
    var showTitle = true
    @Environment(PlayerEngine.self) private var player

    var body: some View {
        let cast = player.cast
        let route = AudioRouteMonitor.shared
        let name = cast.isCasting || cast.isConnecting ? cast.deviceName : route.externalName
        if showTitle || name != nil {
            VStack(spacing: 2) {
                if showTitle { Caption("Now playing") }
                if let name {
                    HStack(spacing: 4) {
                        Image(systemName: cast.isCasting || cast.isConnecting ? "tv" : route.isAirPlay ? "airplayaudio" : "headphones")
                        Text(cast.isConnecting ? "Connecting to \(name)…" : name).lineLimit(1)
                    }
                    .font(.ytp(11, .semibold))
                    .foregroundStyle(Theme.accent)
                    .transition(.opacity)
                    .accessibilityLabel("Playing on \(name)")
                }
            }
            .animation(Motion.fade, value: cast.deviceName ?? route.externalName)
        }
    }
}

/// The output picker: this iPhone (with its AirPlay / Bluetooth route through the system picker) and the Google
/// Cast devices on the Wi-Fi, with the receiver's volume and "Stop casting" while a session is on.
struct OutputPickerSheet: View {
    @Environment(PlayerEngine.self) private var player
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let cast = player.cast
        let route = AudioRouteMonitor.shared
        NavigationStack {
            List {
                Section {
                    Button {
                        if cast.isCasting || cast.isConnecting { cast.stopCasting() }
                        dismiss()
                    } label: {
                        row(icon: "iphone", title: "This iPhone", detail: cast.isCasting ? nil : route.externalName,
                            selected: !cast.isCasting && !cast.isConnecting)
                    }
                    row(icon: "airplayaudio", title: "AirPlay & Bluetooth", detail: route.isAirPlay ? route.externalName : nil, selected: false)
                        .overlay { SystemRoutePicker() }
                } footer: {
                    Text("AirPlay sends the sound from this iPhone, so every source plays, including your cache and music folder.")
                }
                Section {
                    if let problem = cast.problem {
                        Text(problem).font(.ytp(14)).foregroundStyle(Theme.muted)
                    } else if cast.devices.isEmpty {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Looking for Cast devices on this Wi-Fi…").font(.ytp(14)).foregroundStyle(Theme.muted)
                        }
                    }
                    ForEach(cast.devices) { d in
                        Button { cast.connect(d) } label: {
                            row(icon: "tv", title: d.name, detail: detail(for: d, cast: cast),
                                selected: cast.isCasting && cast.deviceName == d.name)
                        }
                    }
                    if cast.isCasting, let v = cast.volume {
                        HStack(spacing: 10) {
                            Image(systemName: "speaker.fill").foregroundStyle(Theme.muted)
                            Slider(value: Binding(get: { Double(v) }, set: { cast.setVolume(Float($0)) }), in: 0...1)
                                .tint(Theme.accent)
                                .accessibilityLabel("Volume on \(cast.deviceName ?? "the Cast device")")
                            Image(systemName: "speaker.wave.3.fill").foregroundStyle(Theme.muted)
                        }
                    }
                    if cast.isCasting || cast.isConnecting {
                        Button(role: .destructive) { cast.stopCasting() } label: { Text("Stop casting") }
                    }
                } header: {
                    Text("Google Cast")
                } footer: {
                    Text("A Cast device plays the songs itself; the lock screen keeps controlling it.")
                }
            }
            .scrollContentBackground(.hidden)
            .navigationTitle("Play on")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .onAppear { cast.beginDiscovery() }
        .onDisappear { cast.endDiscovery() }
    }

    private func detail(for d: CastDevice, cast: CastController) -> String? {
        if cast.isConnecting && cast.deviceName == d.name { return "Connecting…" }
        return d.model
    }

    private func row(icon: String, title: String, detail: String?, selected: Bool) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).font(.system(size: 17)).foregroundStyle(selected ? Theme.accent : Theme.text).frame(width: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.ytp(16, .semibold)).foregroundStyle(Theme.text)
                if let detail { Text(detail).font(.ytp(13)).foregroundStyle(Theme.muted).lineLimit(1) }
            }
            Spacer()
            if selected { Image(systemName: "checkmark").font(.system(size: 15, weight: .bold)).foregroundStyle(Theme.accent) }
        }
        .contentShape(Rectangle())
    }
}
#endif
