#if os(iOS)
import SwiftUI
import YTPCore
import YTPData

// MARK: - Artwork sources

/// Where album covers come from: an ordered list with toggles, like Audio sources. The first confident match wins;
/// YouTube's thumbnail is always the last resort and can't be turned off. Device-only (not synced).
struct ArtworkSourcesPage: View {
    @Environment(AppModel.self) private var model
    @State private var list: [ArtworkSourcePref] = []
    @State private var cached = 0
    @State private var confirmClear = false

    private var kv: any KeyValueStore { AppEnvironment.shared.store.settings }
    private var service: ArtworkService? { AppEnvironment.shared.data.artwork.service }

    private func note(_ id: ArtworkSourceID) -> String {
        switch id {
        case .plex: model.status.plex.connected ? ArtworkSourceID.plex.detail : "Plex isn't connected"
        case .lastfm: AppEnvironment.shared.data.lastfm.hasKeys ? ArtworkSourceID.lastfm.detail : "Add your Last.fm API key first"
        default: id.detail
        }
    }

    private func usable(_ id: ArtworkSourceID) -> Bool {
        switch id {
        case .plex: model.status.plex.connected
        case .lastfm: AppEnvironment.shared.data.lastfm.hasKeys
        default: true
        }
    }

    var body: some View {
        List {
            SettingsGroup("Order", footer: "Drag to reorder. The first source with a confident match supplies the cover.",
                          info: "For each album the app asks these from top to bottom and uses the first cover that clearly matches the artist and album. Covers below YouTube are never reached. If nothing matches, the YouTube thumbnail is used. Results are remembered per album; misses are retried after a week.") {
                ForEach(Array(list.enumerated()), id: \.element.id) { i, pref in
                    HStack(spacing: 10) {
                        Text("\(i + 1)").font(.subheadline.weight(.semibold)).foregroundStyle(Theme.muted).frame(width: 18)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(pref.id.title).foregroundStyle(pref.on ? Theme.text : Theme.muted)
                            Text((pref.on ? "" : "Off · ") + note(pref.id)).font(.footnote)
                                .foregroundStyle(pref.on && !usable(pref.id) ? Theme.warn : Theme.muted).lineLimit(2)
                        }
                        Spacer(minLength: 4)
                        Toggle("", isOn: Binding(get: { pref.on }, set: { set(pref.id, $0) }))
                            .labelsHidden().tint(Theme.accent).disabled(pref.id == .youtube)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityAction(named: "Move up") { move(i, -1) }
                    .accessibilityAction(named: "Move down") { move(i, 1) }
                }
                .onMove { from, to in
                    list.move(fromOffsets: from, toOffset: to)
                    save()
                }
            }
            SettingsGroup("Cache", footer: "Covers are looked up once per album and remembered on this device.") {
                LabeledContent("Albums remembered", value: "\(cached)")
                Button("Clear artwork cache", role: .destructive) { confirmClear = true }
            }
        }
        .environment(\.editMode, .constant(.active))
        .settingsPage("Artwork sources")
        .onAppear { list = ArtworkSources.load(kv); cached = service?.cachedCount() ?? 0 }
        .confirmationDialog("Forget the remembered album covers? They are looked up again as you listen.", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Clear artwork cache", role: .destructive) {
                service?.clearCache()
                cached = 0
                model.showToast("Artwork cache cleared")
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func move(_ i: Int, _ d: Int) {
        guard list.indices.contains(i + d) else { return }
        list.swapAt(i, i + d)
        save()
    }

    private func set(_ id: ArtworkSourceID, _ on: Bool) {
        guard id != .youtube, let i = list.firstIndex(where: { $0.id == id }) else { return }
        list[i].on = on
        save()
    }

    /// Changing the order or toggles invalidates the remembered results (their signature no longer matches), so
    /// covers are looked up again lazily.
    private func save() {
        ArtworkSources.save(list, kv)
        cached = service?.cachedCount() ?? 0
    }
}
#endif
