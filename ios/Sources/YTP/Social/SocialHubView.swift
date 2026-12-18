#if os(iOS)
import SwiftUI
import UIKit
import YTPCore
import YTPData

/// Social Hub combining Listening Rooms (Jam) and Collaborative Playlists & Shared Blends.
struct SocialHubView: View {
    enum Segment: String, Hashable {
        case jam
        case collab
    }

    @Environment(PlayerEngine.self) private var player
    @Environment(AppModel.self) private var model
    @State private var social = SocialService.shared
    @State private var segment: Segment = .jam

    // Jam inputs
    @State private var newRoomName = ""
    @State private var joinRoomCode = ""

    // Collab & Blend inputs
    @State private var newPlaylistName = ""
    @State private var joinPlaylistCode = ""
    @State private var blendFriendName = ""
    @State private var showBlendSheet = false
    @State private var showConnectSheet = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                headerRow
                if social.usingOfflinePreview {
                    Notice("No sync server configured — running in Local Preview mode. Connect a YTP server in Settings to sync Jams and Shared Blends across devices.", style: .plain)
                }
                if let err = social.errorMessage {
                    ErrorLine(err)
                }

                SegmentedTabs(
                    items: [
                        (id: Segment.jam, label: "Listening Rooms"),
                        (id: Segment.collab, label: "Collab & Blends"),
                    ],
                    selection: $segment
                )

                if segment == .jam {
                    jamContent
                } else {
                    collabContent
                }
            }
            .padding(.horizontal, Metrics.page)
            .padding(.bottom, 24)
        }
        .background(Theme.bg.ignoresSafeArea())
        .navigationTitle("Jam & Collab")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showConnectSheet = true
                } label: {
                    Image(systemName: "hifispeaker.2")
                }
                .accessibilityLabel("Connected Devices")
            }
        }
        .sheet(isPresented: $showConnectSheet) {
            ConnectDevicesSheet()
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .ytpSheetBackground(Theme.bg2)
        }
        .sheet(isPresented: $showBlendSheet) {
            createBlendSheet
                .presentationDetents([.medium])
                .presentationDragIndicator(.visible)
                .ytpSheetBackground(Theme.bg2)
        }
        .sheet(item: Binding(
            get: { social.selectedPlaylist },
            set: { social.selectedPlaylist = $0 }
        )) { playlist in
            CollaborativePlaylistSheet(playlist: playlist)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
                .ytpSheetBackground(Theme.bg)
        }
        .task {
            await social.loadRooms()
            await social.loadPlaylists()
        }
    }

    // MARK: - Header

    private var headerRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "person.crop.circle.fill")
                .font(.system(size: 22))
                .foregroundStyle(Theme.accent)
            TextField("Your display name", text: Binding(
                get: { social.displayName },
                set: { social.displayName = $0 }
            ))
            .font(.ytp(15, .semibold))
            .foregroundStyle(Theme.text)
            .textInputAutocapitalization(.words)
            .autocorrectionDisabled()
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 12)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.bg2))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.line, lineWidth: 1))
        .padding(.top, 8)
    }

    // MARK: - Listening Rooms (Jam)

    @ViewBuilder
    private var jamContent: some View {
        if let room = social.activeRoom {
            activeRoomView(room)
        } else {
            Panel("Start a Jam", dot: .ok) {
                MutedText("Listen together in real time. Share the 6-character code so friends can tune in and add songs to the shared queue.")
                TextField("Room name (e.g. Late Night Drive)", text: $newRoomName)
                    .ytpField()
                Button {
                    Haptics.light()
                    Task {
                        let created = await social.createRoom(name: newRoomName, player: player)
                        if created != nil {
                            newRoomName = ""
                            model.showToast("Jam started!")
                        }
                    }
                } label: {
                    Label("Start Jam Session", systemImage: "waveform.badge.plus")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.pill(.primary))
            }

            Panel("Join by Code") {
                HStack(spacing: 10) {
                    TextField("6-CHAR CODE", text: $joinRoomCode)
                        .ytpField()
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                    Button("Join") {
                        Haptics.light()
                        Task {
                            let joined = await social.joinRoom(code: joinRoomCode)
                            if joined != nil { joinRoomCode = "" }
                        }
                    }
                    .buttonStyle(.pill(.primary))
                    .disabled(joinRoomCode.trimmingCharacters(in: .whitespaces).count < 4)
                }
            }

            if !social.rooms.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Caption("Active Rooms")
                    ForEach(social.rooms) { room in
                        Button {
                            Task { _ = await social.joinRoom(code: room.code) }
                        } label: {
                            HStack(spacing: 12) {
                                CoverView(src: room.track?.thumbnail, size: 48, radius: 8, track: room.track)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(room.name).font(.ytp(15, .semibold)).foregroundStyle(Theme.text)
                                    Text("Host: \(room.hostName) · \(room.participants.count) listening")
                                        .font(.ytp(13)).foregroundStyle(Theme.muted)
                                }
                                Spacer()
                                Text(room.code)
                                    .font(.ytp(12, .bold).monospaced())
                                    .foregroundStyle(Theme.accent)
                                    .padding(.vertical, 4).padding(.horizontal, 8)
                                    .background(Capsule().fill(Theme.accent.opacity(0.16)))
                            }
                            .padding(12)
                            .background(RoundedRectangle(cornerRadius: 12).fill(Theme.bg2))
                            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.line, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func activeRoomView(_ room: ListeningRoom) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Panel(room.name, dot: .ok, pill: social.isHostingRoom ? "Hosting" : "Live") {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("JOIN CODE").font(.ytp(10, .bold)).foregroundStyle(Theme.muted)
                        Text(room.code)
                            .font(.ytp(24, .bold).monospaced())
                            .foregroundStyle(Theme.accent)
                    }
                    Spacer()
                    Button {
                        UIPasteboard.general.string = room.code
                        model.showToast("Copied Jam code \(room.code)")
                    } label: {
                        Label("Copy", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(.pill(.ghost, small: true))

                    Button {
                        ShareService.share(room: room)
                    } label: {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(.pill(.primary, small: true))
                }

                // Participants chips
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(room.participants, id: \.self) { person in
                            HStack(spacing: 4) {
                                Image(systemName: person == room.hostName ? "crown.fill" : "person.fill")
                                    .font(.system(size: 10))
                                    .foregroundStyle(person == room.hostName ? Theme.warn : Theme.muted)
                                Text(person).font(.ytp(12, .semibold)).foregroundStyle(Theme.text)
                            }
                            .padding(.vertical, 5).padding(.horizontal, 10)
                            .background(Capsule().fill(Theme.bg3))
                        }
                    }
                }

                // Live synced Now Playing card
                if let track = room.track {
                    HStack(spacing: 12) {
                        CoverView(src: track.thumbnail, size: 54, videoId: track.videoId, radius: 8, track: track)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(room.isPlaying ? "NOW PLAYING IN JAM" : "PAUSED IN JAM")
                                .font(.ytp(10, .bold)).foregroundStyle(Theme.accent)
                            Text(track.title).font(.ytp(15, .semibold)).foregroundStyle(Theme.text).lineLimit(1)
                            Text(track.artist).font(.ytp(13)).foregroundStyle(Theme.muted).lineLimit(1)
                        }
                        Spacer()
                        Button {
                            if social.isHostingRoom {
                                player.toggle()
                                Task { await social.syncHostState(from: player) }
                            } else {
                                Task {
                                    await player.play(tracks: [track], startingAt: 0)
                                    if room.position > 1 { player.seek(to: room.position) }
                                }
                            }
                        } label: {
                            Image(systemName: room.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                                .font(.system(size: 32))
                                .foregroundStyle(Theme.accent)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Theme.bg3.opacity(0.75)))
                }

                HStack(spacing: 10) {
                    if let current = player.queue.current?.track {
                        Button {
                            Task { await social.addTrackToRoom(current) }
                        } label: {
                            Label("Add Current Song", systemImage: "plus.circle")
                        }
                        .buttonStyle(.pill(.ghost, small: true))
                    }
                    if social.isHostingRoom {
                        Button {
                            Task {
                                await social.syncHostState(from: player)
                                model.showToast("Synced room with your player")
                            }
                        } label: {
                            Label("Sync Now", systemImage: "arrow.triangle.2.circlepath")
                        }
                        .buttonStyle(.pill(.ghost, small: true))
                    }
                    Spacer()
                    Button("Leave") {
                        social.leaveRoom()
                        model.showToast("Left Jam")
                    }
                    .buttonStyle(.pill(.danger, small: true))
                }
            }

            if !room.queue.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Caption("Shared Queue (\(room.queue.count))")
                    TrackList(tracks: room.queue) { idx in
                        Task {
                            await player.play(tracks: room.queue, startingAt: idx)
                            if social.isHostingRoom {
                                await social.syncHostState(from: player)
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Collaborative Playlists & Shared Blends

    @ViewBuilder
    private var collabContent: some View {
        // Shared Blend hero card
        Panel("Shared Blend", pill: "Mix") {
            MutedText("Interleave your top library songs with a friend's favorites into a single shareable Blend playlist.")
            Button {
                Haptics.light()
                showBlendSheet = true
            } label: {
                Label("Create Shared Blend", systemImage: "sparkles")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.pill(.primary))
        }

        // Create collaborative playlist
        Panel("New Collaborative Playlist") {
            HStack(spacing: 10) {
                TextField("Playlist name", text: $newPlaylistName)
                    .ytpField()
                Button("Create") {
                    Haptics.light()
                    Task {
                        let seed = player.queue.current.map { [$0.track] } ?? []
                        let created = await social.createPlaylist(name: newPlaylistName, initialTracks: seed)
                        if created != nil {
                            newPlaylistName = ""
                            model.showToast("Collaborative playlist created")
                        }
                    }
                }
                .buttonStyle(.pill(.primary))
                .disabled(newPlaylistName.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }

        // Join playlist by code
        Panel("Open by Share Code") {
            HStack(spacing: 10) {
                TextField("6-CHAR CODE", text: $joinPlaylistCode)
                    .ytpField()
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                Button("Open") {
                    Haptics.light()
                    Task {
                        let pl = await social.joinPlaylist(code: joinPlaylistCode)
                        if pl != nil { joinPlaylistCode = "" }
                    }
                }
                .buttonStyle(.pill(.ghost))
                .disabled(joinPlaylistCode.trimmingCharacters(in: .whitespaces).count < 4)
            }
        }

        if !social.playlists.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Caption("Your Collaborative Playlists & Blends")
                ForEach(social.playlists) { pl in
                    Button {
                        social.selectedPlaylist = pl
                    } label: {
                        HStack(spacing: 12) {
                            CoverView(src: pl.tracks.first?.track.thumbnail, size: 52, radius: 8, track: pl.tracks.first?.track)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(pl.name).font(.ytp(15, .semibold)).foregroundStyle(Theme.text).lineLimit(1)
                                Text("\(pl.tracks.count) tracks · \(pl.contributors.joined(separator: ", "))")
                                    .font(.ytp(13)).foregroundStyle(Theme.muted).lineLimit(1)
                            }
                            Spacer()
                            Text(pl.code)
                                .font(.ytp(12, .bold).monospaced())
                                .foregroundStyle(Theme.accent)
                                .padding(.vertical, 4).padding(.horizontal, 8)
                                .background(Capsule().fill(Theme.accent.opacity(0.16)))
                        }
                        .padding(12)
                        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.bg2))
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.line, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var createBlendSheet: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                MutedText("We'll pull your top songs from your library and recent plays, interleave them into a Blend, and generate a 6-character code so your friend can add their songs too.")
                TextField("Friend's name (e.g. Alex)", text: $blendFriendName)
                    .ytpField()
                Button {
                    Task {
                        let (myTracks, extraTracks) = await gatherBlendTracks()
                        let friend = blendFriendName.trimmingCharacters(in: .whitespacesAndNewlines)
                        let created = await social.createBlend(
                            myTracks: myTracks,
                            friendName: friend.isEmpty ? "Friend" : friend,
                            friendTracks: extraTracks
                        )
                        if created != nil {
                            blendFriendName = ""
                            showBlendSheet = false
                            model.showToast("Shared Blend ready!")
                        }
                    }
                } label: {
                    Label("Build Shared Blend", systemImage: "sparkles")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.pill(.primary))
                Spacer()
            }
            .padding(Metrics.page)
            .background(Theme.bg2.ignoresSafeArea())
            .navigationTitle("Create Shared Blend")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showBlendSheet = false }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func gatherBlendTracks() async -> ([Track], [Track]) {
        let env = AppEnvironment.shared
        var pool: [Track] = []
        var seen = Set<String>()
        func append(_ t: Track) {
            if seen.insert(t.videoId).inserted { pool.append(t) }
        }
        if let cur = player.queue.current?.track { append(cur) }
        if let hist = try? await env.data.history.history() {
            for item in hist.prefix(15) { append(item.track) }
        }
        if let liked = try? await env.data.library.liked(LikedFilter()) {
            for entry in liked.prefix(25) {
                if let t = entry.track { append(t) }
            }
        }
        let mine = Array(pool.prefix(12))
        let second = Array(pool.dropFirst(12).prefix(8))
        return (mine, second)
    }
}

/// Detail sheet for a Collaborative Playlist / Shared Blend.
private struct CollaborativePlaylistSheet: View {
    let playlist: CollaborativePlaylist
    @Environment(PlayerEngine.self) private var player
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var social = SocialService.shared

    private var livePlaylist: CollaborativePlaylist {
        social.playlists.first(where: { $0.code == playlist.code }) ?? playlist
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 14) {
                        CoverView(src: livePlaylist.tracks.first?.track.thumbnail, size: 78, radius: 12, track: livePlaylist.tracks.first?.track)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(livePlaylist.name).font(.ytp(20, .bold)).foregroundStyle(Theme.text)
                            if let desc = livePlaylist.description {
                                Text(desc).font(.ytp(13)).foregroundStyle(Theme.muted)
                            }
                            Text("Code: \(livePlaylist.code) · \(livePlaylist.contributors.joined(separator: ", "))")
                                .font(.ytp(12, .semibold)).foregroundStyle(Theme.accent)
                        }
                        Spacer()
                    }

                    HStack(spacing: 10) {
                        Button {
                            let tracks = livePlaylist.tracks.map(\.track)
                            guard !tracks.isEmpty else { return }
                            Task { await player.play(tracks: tracks, startingAt: 0) }
                        } label: {
                            Label("Play All", systemImage: "play.fill")
                        }
                        .buttonStyle(.pill(.primary, small: true))
                        .disabled(livePlaylist.tracks.isEmpty)

                        if let cur = player.queue.current?.track {
                            Button {
                                Task { await social.addTrack(cur, to: livePlaylist.code) }
                            } label: {
                                Label("Add Playing", systemImage: "plus")
                            }
                            .buttonStyle(.pill(.ghost, small: true))
                        }

                        Button {
                            ShareService.sharePlaylist(
                                name: livePlaylist.name,
                                shareCode: livePlaylist.code,
                                trackCount: livePlaylist.tracks.count
                            )
                        } label: {
                            Label("Share", systemImage: "square.and.arrow.up")
                        }
                        .buttonStyle(.pill(.ghost, small: true))
                    }

                    if livePlaylist.tracks.isEmpty {
                        Notice("No tracks yet. Play a song and tap \"Add Playing\", or share code \(livePlaylist.code) with friends.")
                    } else {
                        LazyVStack(spacing: 4) {
                            ForEach(Array(livePlaylist.tracks.enumerated()), id: \.element.id) { idx, item in
                                HStack(spacing: 8) {
                                    TrackRow(
                                        track: item.track,
                                        trailing: AnyView(
                                            HStack(spacing: 6) {
                                                Text(item.addedBy)
                                                    .font(.ytp(11, .semibold))
                                                    .foregroundStyle(Theme.muted)
                                                    .padding(.vertical, 3).padding(.horizontal, 7)
                                                    .background(Capsule().fill(Theme.bg3))
                                                Button {
                                                    Task { await social.removeTrack(id: item.id, from: livePlaylist.code) }
                                                } label: {
                                                    Image(systemName: "minus.circle")
                                                        .font(.system(size: 16))
                                                        .foregroundStyle(Theme.muted)
                                                }
                                                .buttonStyle(.plain)
                                            }
                                        ),
                                        showMore: false
                                    ) {
                                        let tracks = livePlaylist.tracks.map(\.track)
                                        Task { await player.play(tracks: tracks, startingAt: idx) }
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(Metrics.page)
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle(livePlaylist.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}
#endif
