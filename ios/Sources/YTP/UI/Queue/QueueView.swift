#if os(iOS)
import SwiftUI
import YTPCore

/// The queue as a sheet (`AppSheet.queue`): inline title and a Done button.
struct QueueSheet: View {
    @Environment(AppModel.self) private var model
    @State private var reordering = false

    var body: some View {
        NavigationStack {
            QueueView()
                .navigationTitle("Queue").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(reordering ? "Finish reordering" : "Reorder") { reordering.toggle() }
                    }
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { model.sheet = nil } }
                }
                .environment(\.queueReordering, reordering)
        }
    }
}

private struct QueueReorderingKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var queueReordering: Bool {
        get { self[QueueReorderingKey.self] }
        set { self[QueueReorderingKey.self] = newValue }
    }
}

/// Queue and history (spec-ui 4.7).
struct QueueView: View {
    enum Mode: Hashable { case upNext, history }

    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player
    @Environment(\.queueReordering) private var reordering
    @State private var mode: Mode = .upNext
    @State private var items: [QueueItem] = []
    @State private var history: [HistoryEntry] = []
    @State private var historyLoaded = false
    @State private var historyFailure: LoadFailure?

    private var queue: Queue { player.queue }

    var body: some View {
        List {
            SegmentedTabs(items: [(Mode.upNext, "Up next"), (Mode.history, "History")], selection: $mode)
                .plainRow(bottom: 8)
            if mode == .upNext { upNext } else { historyList }
        }
        .sheetList()
        // Edit mode only while reordering: an always-active edit mode makes the table swallow the rows' tap gestures
        // (`TrackRow` uses onTapGesture), which killed jump-to-track.
        .environment(\.editMode, .constant(mode == .upNext && reordering ? .active : .inactive))
        .onChange(of: queue, initial: true) { _, q in items = q.items }
        .task(id: mode) { if mode == .history { await loadHistory() } }
    }

    // MARK: Up next

    @ViewBuilder private var upNext: some View {
        VStack(alignment: .leading, spacing: 10) {
            SwitchRow(label: "Autoplay recommendations", isOn: Binding(
                get: { queue.autoplay },
                set: { v in Task { _ = await AppEnvironment.shared.data.queue.setAutoplay(v) } }))
            FlowRow {
                let rep = queue.repeatMode
                let repLabel = rep == .off ? "Repeat" : rep == .all ? "Repeat all" : "Repeat one"
                Button {
                    Haptics.light()
                    player.cycleRepeat()
                } label: {
                    Label(repLabel, systemImage: rep == .one ? "repeat.1" : "repeat")
                }
                .buttonStyle(.pill(rep == .off ? .ghost : .primary, small: true))
                .accessibilityLabel("Repeat: \(rep == .off ? "Off" : rep == .all ? "All" : "One")")
                .help("Cycle repeat mode")
                Button("Shuffle") { Task { _ = await AppEnvironment.shared.data.queue.shuffleUpcoming() } }
                    .buttonStyle(.pill(small: true)).disabled(queue.remaining < 2)
                Button("Save as playlist") { model.openPicker(queue.items.map(\.track)) }
                    .buttonStyle(.pill(small: true)).disabled(queue.items.isEmpty)
                Button("Clear upcoming") { Task { _ = await AppEnvironment.shared.data.queue.clear(all: false) } }
                    .buttonStyle(.pill(small: true)).disabled(queue.remaining == 0)
                Button("Clear all") { Task { _ = await AppEnvironment.shared.data.queue.clear(all: true) } }
                    .buttonStyle(.pill(small: true)).disabled(queue.items.isEmpty)
            }
        }
        .plainRow(bottom: 8)
        if items.isEmpty {
            MutedText("The queue is empty. Search for something or pick a mix on Home.", size: 14).plainRow()
        }
        ForEach(Array(items.enumerated()), id: \.element.uid) { i, item in
            queueRow(i, item)
                .plainRow()
                .deleteDisabled(true)
        }
        .onMove(perform: move)
    }

    private func queueRow(_ i: Int, _ item: QueueItem) -> some View {
        let current = i == queue.index
        return VStack(alignment: .leading, spacing: 0) {
            if i == queue.index + 1 { separator("Up next") }
            else if item.auto, i > queue.index, !(items[i - 1].auto && i - 1 > queue.index) { separator("Autoplay · recommended") }
            TrackRow(track: item.track, active: current, dim: i < queue.index,
                     trailing: AnyView(
                        IconButton(symbol: "xmark", label: "Remove", size: 14, tint: Theme.muted) {
                            Task { _ = await AppEnvironment.shared.data.queue.remove(uid: item.uid) }
                        })) {
                Task { await player.jump(toIndex: i) }
            }
        }
    }

    private func separator(_ text: String) -> some View {
        Caption(text).padding(.top, 14).padding(.bottom, 4)
    }

    /// Absolute indexes; the list is updated locally right away and replaced by the returned queue.
    private func move(from: IndexSet, to destination: Int) {
        guard let source = from.first else { return }
        let target = destination > source ? destination - 1 : destination
        guard target != source else { return }
        items.move(fromOffsets: from, toOffset: destination)
        Task { _ = await AppEnvironment.shared.data.queue.move(from: source, to: target) }
    }

    // MARK: History

    @ViewBuilder private var historyList: some View {
        if let f = historyFailure, !f.offline { ErrorLine(f.message).plainRow() }
        if historyLoaded && history.isEmpty { MutedText("Nothing played yet.", size: 14).plainRow() }
        if !historyLoaded && historyFailure == nil { Spinner().plainRow() }
        ForEach(Array(history.enumerated()), id: \.offset) { _, entry in
            TrackRow(track: entry.track, active: false, trailing: AnyView(historyTag(entry))) {
                Task { await player.playRadio(from: entry.track) }
            }
            .plainRow()
        }
    }

    private func historyTag(_ e: HistoryEntry) -> some View {
        var text = Date(timeIntervalSince1970: TimeInterval(e.playedAt)).formatted(.dateTime.month(.abbreviated).day().hour().minute())
        if e.source != "youtube", let s = AudioSource(rawValue: e.source) { text += " · \(s.label)" }
        if e.scrobbled { text += " ✓" }
        return Text(text).font(.ytp(11)).foregroundStyle(Theme.muted).multilineTextAlignment(.trailing).frame(maxWidth: 80)
    }

    private func loadHistory() async {
        historyFailure = nil
        do { history = try await AppEnvironment.shared.data.history.history() } catch { historyFailure = LoadFailure.from(error) }
        historyLoaded = true
    }
}
#endif
