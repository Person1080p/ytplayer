#if os(iOS)
import SwiftUI
import YTPCore
import YTPData

/// A local playlist (spec-ui 4.6): custom cover & description, sorting, multi-select bulk actions,
/// pin/unpin, folder badge, duplicate detection, inline rename, drag reorder, and swipe remove.
struct PlaylistDetailView: View {
    let id: Int
    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player
    @Environment(\.dismiss) private var dismiss

    @State private var playlist: Playlist?
    @State private var meta: PlaylistMeta = PlaylistMeta(playlistId: 0)
    @State private var folderName: String?
    @State private var isPinned = false
    @State private var coverReloadToken = 0

    @State private var title = ""
    @State private var confirmDelete = false
    @State private var editOpen = false
    @State private var failure: LoadFailure?
    @FocusState private var renaming: Bool
    @State private var reveals = RevealTracker()

    /// `nil` means Custom Order (supports drag-to-reorder).
    @State private var sortOrder: TrackSortOrder?
    @State private var sortAscending = true

    @State private var selecting = false
    @State private var selectedIndices: Set<Int> = []

    private struct IndexedTrack: Identifiable {
        let originalIndex: Int
        let track: Track
        var id: String { "\(originalIndex)-\(track.videoId)" }
    }

    private var org: PlaylistOrganizationStore {
        PlaylistOrganizationStore(db: AppEnvironment.shared.store.db, clock: SystemClock(), changes: AppEnvironment.shared.changes)
    }

    private var tracks: [Track] { playlist?.tracks ?? [] }

    private var displayedItems: [IndexedTrack] {
        let indexed = tracks.enumerated().map { IndexedTrack(originalIndex: $0.offset, track: $0.element) }
        guard let sortOrder else { return indexed }
        switch sortOrder {
        case .dateAdded:
            return sortAscending ? indexed : Array(indexed.reversed())
        case .title:
            return indexed.sorted { a, b in
                let cmp = a.track.title.localizedCaseInsensitiveCompare(b.track.title)
                if cmp != .orderedSame { return sortAscending ? (cmp == .orderedAscending) : (cmp == .orderedDescending) }
                return a.originalIndex < b.originalIndex
            }
        case .artist:
            return indexed.sorted { a, b in
                let cmp = a.track.artist.localizedCaseInsensitiveCompare(b.track.artist)
                if cmp != .orderedSame { return sortAscending ? (cmp == .orderedAscending) : (cmp == .orderedDescending) }
                return a.originalIndex < b.originalIndex
            }
        case .duration:
            return indexed.sorted { a, b in
                switch (a.track.duration, b.track.duration) {
                case let (da?, db?) where da != db:
                    return sortAscending ? (da < db) : (da > db)
                case (_?, nil): return true
                case (nil, _?): return false
                default: return a.originalIndex < b.originalIndex
                }
            }
        }
    }

    private var displayedTracks: [Track] { displayedItems.map(\.track) }

    private var duplicateCount: Int {
        var seen = Set<String>()
        var dupes = 0
        for t in tracks where !seen.insert(t.videoId).inserted { dupes += 1 }
        return dupes
    }

    private var selectedTracks: [Track] {
        displayedItems.filter { selectedIndices.contains($0.originalIndex) }.map(\.track)
    }

    private var canReorder: Bool {
        !selecting && sortOrder == nil
    }

    var body: some View {
        List {
            headerSection.plainRow(top: 8, bottom: 8)

            if duplicateCount > 0 {
                duplicateBanner.plainRow(top: 0, bottom: 8)
            }

            if sortOrder != nil {
                sortBanner.plainRow(top: 0, bottom: 6)
            }

            ForEach(Array(displayedItems.enumerated()), id: \.element.id) { displayPos, item in
                let isSelected = selectedIndices.contains(item.originalIndex)
                TrackRow(
                    track: item.track,
                    leading: selecting ? AnyView(
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 21))
                            .foregroundStyle(isSelected ? Theme.accent : Theme.muted)
                            .frame(width: 28)
                    ) : nil,
                    trailing: selecting ? nil : AnyView(
                        IconButton(symbol: "xmark", label: "Remove", size: 14, tint: Theme.muted) {
                            remove(at: item.originalIndex)
                        }
                    ),
                    showMore: !selecting
                ) {
                    if selecting {
                        toggleSelection(item.originalIndex)
                    } else {
                        Task { await player.play(tracks: displayedTracks, startingAt: displayPos) }
                    }
                }
                .revealOnce(id: "\(id)-\(item.originalIndex)", tracker: reveals, delay: Double(min(displayPos, 8)) * 0.03)
                .plainRow()
                .deleteDisabled(true)
                .swipeActions {
                    if !selecting {
                        Button(role: .destructive) { remove(at: item.originalIndex) } label: { Label("Remove", systemImage: "trash") }
                    }
                }
            }
            .onMove { from, to in
                guard canReorder, var list = playlist?.tracks else { return }
                list.move(fromOffsets: from, toOffset: to)
                save(list)
            }
        }
        .pageList()
        .environment(\.editMode, .constant(canReorder ? .active : .inactive))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbarItems }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if selecting {
                bulkActionBar
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(Motion.snappy, value: selecting)
        .task { await load() }
        .onChange(of: renaming) { _, now in if !now { commitRename() } }
        .sheet(isPresented: $editOpen) {
            PlaylistEditSheet(
                playlistId: id,
                initialName: playlist?.name ?? title,
                fallbackThumbnail: tracks.first?.thumbnail
            ) {
                coverReloadToken += 1
                Task { await load() }
            }
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
            .ytpSheetBackground(Theme.bg)
            .preferredColorScheme(.dark)
        }
        .confirmationDialog("Delete “\(playlist?.name ?? "")”?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                Task {
                    do {
                        org.unpin(kind: .playlist, itemId: String(id))
                        try await AppEnvironment.shared.data.playlists.delete(id: id)
                        dismiss()
                    } catch { model.showError(error) }
                }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    // MARK: - Subviews

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 14) {
                PlaylistCoverView(
                    customCoverPath: meta.customCoverPath,
                    fallbackThumbnail: tracks.first?.thumbnail,
                    size: 120,
                    radius: 10,
                    reloadToken: coverReloadToken
                )
                .onTapGesture { editOpen = true }

                VStack(alignment: .leading, spacing: 6) {
                    TextField("Playlist name", text: $title)
                        .font(.ytp(22, .bold))
                        .foregroundStyle(Theme.text)
                        .focused($renaming)
                        .submitLabel(.done)
                        .onSubmit { commitRename() }

                    if let desc = meta.description, !desc.isEmpty {
                        Text(desc)
                            .font(.ytp(13))
                            .foregroundStyle(Theme.text.opacity(0.82))
                            .lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    HStack(spacing: 6) {
                        MutedText("\(tracks.count) song\(tracks.count == 1 ? "" : "s")")
                            .contentTransition(.numericText())
                            .motion(Motion.smooth, value: tracks.count)
                        if let folderName {
                            Text("·").foregroundStyle(Theme.muted)
                            Label(folderName, systemImage: "folder.fill")
                                .font(.ytp(12, .medium))
                                .foregroundStyle(Theme.accent)
                                .lineLimit(1)
                        }
                        if isPinned {
                            Image(systemName: "pin.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(Theme.accent)
                        }
                    }
                }
            }

            GlassGroup(spacing: 8) {
                FlowRow {
                    PlayActions(tracks: displayedTracks)
                    CollectionDownloadButton(tracks: displayedTracks, collectionId: "playlist:\(id)")
                    Button {
                        ShareService.sharePlaylist(name: title.isEmpty ? "Playlist" : title, id: id, trackCount: tracks.count)
                    } label: { Label("Share", systemImage: "square.and.arrow.up") }
                        .buttonStyle(.glassCapsule())
                    Button("Delete") { confirmDelete = true }.buttonStyle(.pill(.danger))
                }
            }

            if let f = failure, !f.offline { ErrorLine(f.message) }
        }
    }

    private var duplicateBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 14))
                .foregroundStyle(Theme.warn)
            Text("\(duplicateCount) duplicate song\(duplicateCount == 1 ? "" : "s") in this playlist")
                .font(.ytp(13, .medium))
                .foregroundStyle(Theme.text)
            Spacer(minLength: 6)
            Button("Remove") { removeDuplicates() }
                .buttonStyle(.pill(small: true))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.warn.opacity(0.14)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.warn.opacity(0.35), lineWidth: 1))
    }

    private var sortBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: sortAscending ? "arrow.up" : "arrow.down")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Theme.accent)
            Text("Sorted by \(sortOrder?.title ?? "Order")")
                .font(.ytp(12, .medium))
                .foregroundStyle(Theme.muted)
            Spacer()
            Button("Reset order") {
                sortOrder = nil
                sortAscending = true
            }
            .font(.ytp(12, .semibold))
            .foregroundStyle(Theme.accent)
            .buttonStyle(.plain)
        }
        .padding(.vertical, 2)
    }

    private var bulkActionBar: some View {
        VStack(spacing: 8) {
            HStack {
                Text("\(selectedIndices.count) selected")
                    .font(.ytp(13, .semibold))
                    .foregroundStyle(Theme.text)
                Spacer()
                Button(selectedIndices.count == tracks.count ? "Deselect All" : "Select All") {
                    if selectedIndices.count == tracks.count {
                        selectedIndices.removeAll()
                    } else {
                        selectedIndices = Set(tracks.indices)
                    }
                }
                .font(.ytp(13, .semibold))
                .foregroundStyle(Theme.accent)
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 4)

            HStack(spacing: 8) {
                bulkButton("Play Next", symbol: "text.insert") {
                    let chosen = selectedTracks
                    Task { await player.enqueue(chosen, at: .next) }
                    model.showToast("Playing \(chosen.count) song\(chosen.count == 1 ? "" : "s") next")
                    exitSelection()
                }
                bulkButton("Queue", symbol: "list.bullet") {
                    let chosen = selectedTracks
                    Task { await player.enqueue(chosen, at: .end) }
                    model.showToast("Added \(chosen.count) song\(chosen.count == 1 ? "" : "s") to queue")
                    exitSelection()
                }
                bulkButton("Playlist", symbol: "music.note.list") {
                    let chosen = selectedTracks
                    exitSelection()
                    model.openPicker(chosen)
                }
                bulkButton("Remove", symbol: "trash", destructive: true) {
                    removeSelected()
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .glassSurface(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

    private func bulkButton(_ label: String, symbol: String, destructive: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: symbol).font(.system(size: 16, weight: .semibold))
                Text(label).font(.ytp(11, .medium)).lineLimit(1)
            }
            .foregroundStyle(destructive ? Theme.danger : Theme.text)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(selectedIndices.isEmpty)
        .opacity(selectedIndices.isEmpty ? 0.4 : 1)
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder private var toolbarItems: some ToolbarContent {
        if selecting {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Done") { exitSelection() }
                    .fontWeight(.semibold)
            }
        } else {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    selectedIndices.removeAll()
                    selecting = true
                } label: {
                    Text("Select")
                }
                .disabled(tracks.isEmpty)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button { editOpen = true } label: {
                        Label("Edit cover & details…", systemImage: "pencil")
                    }
                    Button { togglePin() } label: {
                        Label(isPinned ? "Unpin playlist" : "Pin playlist", systemImage: isPinned ? "pin.slash" : "pin")
                    }
                    Divider()
                    Menu {
                        Button {
                            sortOrder = nil
                            sortAscending = true
                        } label: {
                            Label("Custom Order", systemImage: sortOrder == nil ? "checkmark" : "line.3.horizontal")
                        }
                        ForEach([TrackSortOrder.title, .artist, .duration], id: \.self) { order in
                            Button {
                                if sortOrder == order {
                                    sortAscending.toggle()
                                } else {
                                    sortOrder = order
                                    sortAscending = true
                                }
                            } label: {
                                if sortOrder == order {
                                    Label(order.title, systemImage: sortAscending ? "arrow.up" : "arrow.down")
                                } else {
                                    Text(order.title)
                                }
                            }
                        }
                    } label: {
                        Label("Sort by", systemImage: "arrow.up.arrow.down")
                    }
                    if duplicateCount > 0 {
                        Divider()
                        Button { removeDuplicates() } label: {
                            Label("Remove \(duplicateCount) duplicate\(duplicateCount == 1 ? "" : "s")", systemImage: "sparkles")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("Playlist options")
            }
        }
    }

    // MARK: - Actions

    private func load() async {
        do {
            let p = try await AppEnvironment.shared.data.playlists.playlist(id: id)
            playlist = p
            title = p.name
            let m = org.meta(for: id)
            meta = m
            isPinned = m.pinned || org.isPinned(kind: .playlist, itemId: String(id))
            if let fid = m.folderId {
                folderName = org.folders().first(where: { $0.id == fid })?.name
            } else {
                folderName = nil
            }
        } catch { failure = LoadFailure.from(error) }
    }

    private func togglePin() {
        let next = !isPinned
        org.setPlaylistPinned(id, pinned: next)
        if next {
            let item = PinnedItem(
                kind: .playlist,
                itemId: String(id),
                title: playlist?.name ?? title,
                subtitle: "Playlist · \(tracks.count) song\(tracks.count == 1 ? "" : "s")",
                thumbnail: tracks.first?.thumbnail
            )
            if !org.isPinned(kind: .playlist, itemId: String(id)) {
                org.togglePin(item)
            }
        } else {
            org.unpin(kind: .playlist, itemId: String(id))
        }
        isPinned = next
        Haptics.light()
        model.showToast(next ? "Pinned playlist" : "Unpinned playlist")
    }

    private func toggleSelection(_ originalIndex: Int) {
        if selectedIndices.contains(originalIndex) {
            selectedIndices.remove(originalIndex)
        } else {
            selectedIndices.insert(originalIndex)
        }
    }

    private func exitSelection() {
        selecting = false
        selectedIndices.removeAll()
    }

    private func commitRename() {
        let n = title.trimmingCharacters(in: .whitespaces)
        guard let p = playlist, !n.isEmpty, n != p.name else { title = playlist?.name ?? title; return }
        Task {
            do {
                playlist = try await AppEnvironment.shared.data.playlists.rename(id: id, to: n)
                if isPinned {
                    org.refreshPinnedItem(kind: .playlist, itemId: String(id), title: n)
                }
            } catch {
                model.showError(error)
                title = p.name
            }
        }
    }

    private func remove(at i: Int) {
        guard var list = playlist?.tracks, list.indices.contains(i) else { return }
        list.remove(at: i)
        save(list)
    }

    private func removeSelected() {
        guard let list = playlist?.tracks, !selectedIndices.isEmpty else { return }
        let removedCount = selectedIndices.count
        let remaining = list.enumerated().compactMap { selectedIndices.contains($0.offset) ? nil : $0.element }
        exitSelection()
        save(remaining)
        model.showToast("Removed \(removedCount) song\(removedCount == 1 ? "" : "s")")
    }

    private func removeDuplicates() {
        guard let list = playlist?.tracks else { return }
        var seen = Set<String>()
        let deduped = list.filter { seen.insert($0.videoId).inserted }
        let removed = list.count - deduped.count
        guard removed > 0 else { return }
        save(deduped)
        Haptics.light()
        model.showToast("Removed \(removed) duplicate\(removed == 1 ? "" : "s")")
    }

    private func save(_ list: [Track]) {
        playlist?.tracks = list
        Task {
            do {
                playlist = try await AppEnvironment.shared.data.playlists.setTracks(id: id, list)
            } catch {
                model.showError(error)
                await load()
            }
        }
    }
}
#endif
