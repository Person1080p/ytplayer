#if os(iOS)
import SwiftUI
import YTPCore
import YTPData

/// Manage Hidden Songs, Disliked Songs, and Blocked Artists ("Don't play this artist") with one-tap restore/unblock.
struct ContentFiltersSheet: View {
    var filterStore: ContentFilterStore?
    var showDoneButton: Bool = false

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var rules: [ContentFilterRule] = []
    @State private var confirmClearAll = false

    private var store: ContentFilterStore {
        if let filterStore { return filterStore }
        let env = AppEnvironment.shared
        return ContentFilterStore(db: env.store.db, clock: env.store.clock, changes: env.changes)
    }

    private var blockedArtists: [ContentFilterRule] { rules.filter { $0.kind == .blockedArtist } }
    private var dislikedTracks: [ContentFilterRule] { rules.filter { $0.kind == .dislikedTrack } }
    private var hiddenTracks: [ContentFilterRule] { rules.filter { $0.kind == .hiddenTrack } }

    var body: some View {
        List {
            Section {
                Notice("Hidden songs, disliked songs, and blocked artists are excluded from radio, autoplay, and personalized Discover mixes.")
                    .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                    .listRowBackground(Color.clear)
            }

            if rules.isEmpty {
                Section {
                    VStack(spacing: 10) {
                        Image(systemName: "hand.raised.slash")
                            .font(.system(size: 32, weight: .semibold))
                            .foregroundStyle(Theme.muted)
                        Text("No hidden or blocked items")
                            .font(.ytp(17, .bold))
                            .foregroundStyle(Theme.text)
                        MutedText("Use the ⋯ menu on any song to hide it, dislike it, or stop playing its artist.", size: 14)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 28)
                }
                .listRowBackground(Theme.bg2)
            } else {
                if !blockedArtists.isEmpty {
                    ruleSection(
                        title: "Blocked Artists (\(blockedArtists.count))",
                        symbol: "person.slash.fill",
                        tint: Theme.danger,
                        actionTitle: "Unblock",
                        items: blockedArtists
                    )
                }
                if !dislikedTracks.isEmpty {
                    ruleSection(
                        title: "Disliked Songs (\(dislikedTracks.count))",
                        symbol: "hand.thumbsdown.fill",
                        tint: Theme.warn,
                        actionTitle: "Restore",
                        items: dislikedTracks
                    )
                }
                if !hiddenTracks.isEmpty {
                    ruleSection(
                        title: "Hidden Songs (\(hiddenTracks.count))",
                        symbol: "eye.slash.fill",
                        tint: Theme.muted,
                        actionTitle: "Restore",
                        items: hiddenTracks
                    )
                }

                Section {
                    Button(role: .destructive) {
                        confirmClearAll = true
                    } label: {
                        HStack {
                            Spacer()
                            Text("Clear all filters (\(rules.count))")
                                .font(.ytp(15, .semibold))
                            Spacer()
                        }
                    }
                }
                .listRowBackground(Theme.bg2)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(Theme.bg)
        .tint(Theme.accent)
        .navigationTitle("Hidden & Blocked")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if showDoneButton {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .task { reload() }
        .confirmationDialog("Remove all hidden songs, disliked songs, and blocked artists?", isPresented: $confirmClearAll, titleVisibility: .visible) {
            Button("Clear all filters", role: .destructive) {
                store.clearAll()
                reload()
                model.showToast("Cleared all content filters")
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func ruleSection(
        title: String,
        symbol: String,
        tint: Color,
        actionTitle: String,
        items: [ContentFilterRule]
    ) -> some View {
        Section {
            ForEach(items) { rule in
                HStack(spacing: 12) {
                    Image(systemName: symbol)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(tint)
                        .frame(width: 24)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(rule.label)
                            .font(.ytp(15, .medium))
                            .foregroundStyle(Theme.text)
                            .lineLimit(2)
                        if rule.createdAt > 0 {
                            Text(Date(timeIntervalSince1970: TimeInterval(rule.createdAt)).formatted(date: .abbreviated, time: .omitted))
                                .font(.ytp(11))
                                .foregroundStyle(Theme.muted)
                        }
                    }
                    Spacer(minLength: 8)
                    Button(actionTitle) {
                        remove(rule)
                    }
                    .buttonStyle(.pill(small: true))
                }
                .padding(.vertical, 2)
                .swipeActions(edge: .trailing) {
                    Button(role: .destructive) {
                        remove(rule)
                    } label: {
                        Label(actionTitle, systemImage: "arrow.uturn.backward")
                    }
                }
            }
        } header: {
            Text(title).textCase(nil)
        }
        .listRowBackground(Theme.bg2)
    }

    private func reload() {
        rules = store.allRules()
    }

    private func remove(_ rule: ContentFilterRule) {
        store.remove(kind: rule.kind, key: rule.key)
        reload()
        model.showToast(rule.kind == .blockedArtist ? "Unblocked \(rule.label)" : "Restored \(rule.label)")
    }
}
#endif
