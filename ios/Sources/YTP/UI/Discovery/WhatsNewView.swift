#if os(iOS)
import SwiftUI
import YTPCore
import YTPData

/// "What's New" New Releases feed + Followed Artists manager.
struct WhatsNewView: View {
    enum Tab: String, CaseIterable, Hashable {
        case releases, following
    }

    var followedStore: FollowedArtistsStore?

    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player

    @State private var tab: Tab = .releases
    @State private var releases: [NewReleaseItem] = []
    @State private var artists: [FollowedArtist] = []
    @State private var unseen = 0
    @State private var refreshing = false
    @State private var newArtistName = ""
    @FocusState private var addFieldFocused: Bool

    private var store: FollowedArtistsStore {
        if let followedStore { return followedStore }
        let env = AppEnvironment.shared
        return FollowedArtistsStore(db: env.store.db, clock: env.store.clock, changes: env.changes)
    }

    var body: some View {
        List {
            SegmentedTabs(
                items: [
                    (Tab.releases, unseen > 0 ? "Releases (\(unseen))" : "Releases"),
                    (Tab.following, artists.isEmpty ? "Following" : "Following (\(artists.count))")
                ],
                selection: $tab
            )
            .plainRow(top: 6, bottom: 8)

            if tab == .releases {
                releasesContent
            } else {
                followingContent
            }
        }
        .pageList()
        .navigationTitle("What's New")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await checkForReleases() }
                } label: {
                    if refreshing {
                        ProgressView().tint(Theme.accent)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .disabled(refreshing || artists.isEmpty || !model.youtubeOn)
                .accessibilityLabel("Check for new releases")
            }
        }
        .refreshable {
            await checkForReleases()
        }
        .task { reload() }
    }

    // MARK: - Releases Tab

    @ViewBuilder private var releasesContent: some View {
        HStack(spacing: 8) {
            Button {
                Task { await checkForReleases() }
            } label: {
                Label(refreshing ? "Checking…" : "Check for new releases", systemImage: "sparkles")
            }
            .buttonStyle(.pill(.primary, small: true))
            .disabled(refreshing || artists.isEmpty || !model.youtubeOn)

            if unseen > 0 {
                Button("Mark all seen") {
                    store.markAllSeen()
                    reload()
                }
                .buttonStyle(.pill(small: true))
            }
            Spacer(minLength: 0)
        }
        .plainRow(bottom: 10)

        if !model.youtubeOn {
            Notice("YouTube is off (Settings → Audio sources), so checking for new releases is paused.", style: .warning)
                .plainRow(bottom: 8)
        }

        if artists.isEmpty {
            onboardingCard
                .plainRow(top: 6, bottom: 8)
        } else if releases.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "music.note.house")
                    .font(.system(size: 32, weight: .semibold))
                    .foregroundStyle(Theme.muted)
                Text("No releases loaded yet")
                    .font(.ytp(17, .bold))
                    .foregroundStyle(Theme.text)
                MutedText("You follow \(artists.count) artist\(artists.count == 1 ? "" : "s"). Tap “Check for new releases” or pull down to scan for their latest albums and singles.", size: 14)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 32)
            .padding(.horizontal, 18)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Theme.bg2))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Theme.line, lineWidth: 1))
            .plainRow(top: 6, bottom: 8)
        } else {
            ForEach(releases) { item in
                releaseRow(item)
                    .plainRow(top: 4, bottom: 4)
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        if !item.seen {
                            Button {
                                store.markSeen(id: item.id)
                                reload()
                            } label: {
                                Label("Mark seen", systemImage: "checkmark")
                            }
                            .tint(Theme.accent)
                        }
                    }
            }
        }
    }

    private var onboardingCard: some View {
        VStack(spacing: 12) {
            Image(systemName: "bell.badge.fill")
                .font(.system(size: 34, weight: .semibold))
                .foregroundStyle(Theme.accent)
            Text("Follow artists for new releases")
                .font(.ytp(18, .bold))
                .foregroundStyle(Theme.text)
            MutedText("Follow your favorite artists to track new albums and singles in one feed.", size: 14)
                .multilineTextAlignment(.center)
            Button {
                seedLibraryArtists()
            } label: {
                Label("Follow top library artists", systemImage: "person.badge.plus")
            }
            .buttonStyle(.glassCapsule(prominent: true))
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 32)
        .padding(.horizontal, 20)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Theme.bg2))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Theme.line, lineWidth: 1))
    }

    private func releaseRow(_ item: NewReleaseItem) -> some View {
        Button {
            openRelease(item)
        } label: {
            HStack(spacing: 12) {
                Circle()
                    .fill(item.seen ? Color.clear : Theme.accent)
                    .frame(width: 8, height: 8)

                CoverView(src: item.thumbnail, size: 56, radius: 8)

                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title)
                        .font(.ytp(15, item.seen ? .medium : .bold))
                        .foregroundStyle(Theme.text)
                        .lineLimit(1)
                    Text(item.artistName)
                        .font(.ytp(13))
                        .foregroundStyle(Theme.muted)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        Text(item.kind.capitalized)
                            .font(.ytp(10, .bold))
                            .foregroundStyle(Theme.accent)
                            .padding(.vertical, 2)
                            .padding(.horizontal, 6)
                            .background(Capsule().fill(Theme.accent.opacity(0.16)))
                        if let year = item.year, !year.isEmpty {
                            Text(year)
                                .font(.ytp(11, .medium))
                                .foregroundStyle(Theme.muted)
                        }
                    }
                }

                Spacer(minLength: 4)

                if !item.seen {
                    Button {
                        store.markSeen(id: item.id)
                        reload()
                    } label: {
                        Image(systemName: "checkmark.circle")
                            .font(.system(size: 18))
                            .foregroundStyle(Theme.muted)
                            .frame(width: 34, height: 34)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Mark \(item.title) as seen")
                }

                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.muted)
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 8)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(item.seen ? Color.clear : Theme.bg2))
            .contentShape(Rectangle())
        }
        .buttonStyle(.pressScaleRow)
    }

    // MARK: - Following Tab

    @ViewBuilder private var followingContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                TextField("", text: $newArtistName, prompt: Text("Follow an artist by name").foregroundStyle(Theme.muted))
                    .ytpField()
                    .focused($addFieldFocused)
                    .submitLabel(.done)
                    .onSubmit { followTypedArtist() }
                Button("Follow") { followTypedArtist() }
                    .buttonStyle(.pill(.primary, small: true))
                    .disabled(newArtistName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            Button {
                seedLibraryArtists()
            } label: {
                Label("Follow top library artists", systemImage: "sparkles")
            }
            .buttonStyle(.pill(small: true))
        }
        .plainRow(bottom: 10)

        if artists.isEmpty {
            MutedText("You aren't following any artists yet. Tap “Follow top library artists” or follow artists from any artist page.", size: 14)
                .plainRow(top: 8)
        } else {
            ForEach(artists) { artist in
                HStack(spacing: 12) {
                    Button {
                        if let id = artist.artistId, !id.isEmpty {
                            model.push(.artist(id: id))
                        } else {
                            model.goToArtist(named: artist.name)
                        }
                    } label: {
                        HStack(spacing: 12) {
                            CoverView(src: artist.thumbnail, size: 46, round: true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(artist.name)
                                    .font(.ytp(15, .semibold))
                                    .foregroundStyle(Theme.text)
                                    .lineLimit(1)
                                if artist.lastCheckedAt > 0 {
                                    Text("Checked \(Format.ago(artist.lastCheckedAt, now: AppEnvironment.shared.store.clock.unixNow()))")
                                        .font(.ytp(12))
                                        .foregroundStyle(Theme.muted)
                                } else {
                                    Text("Not checked yet")
                                        .font(.ytp(12))
                                        .foregroundStyle(Theme.muted)
                                }
                            }
                            Spacer(minLength: 4)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Button("Unfollow") {
                        store.unfollow(name: artist.name)
                        reload()
                        model.showToast("Unfollowed \(artist.name)")
                    }
                    .buttonStyle(.pill(small: true))
                }
                .padding(.vertical, 4)
                .plainRow()
                .swipeActions(edge: .trailing) {
                    Button(role: .destructive) {
                        store.unfollow(name: artist.name)
                        reload()
                    } label: {
                        Label("Unfollow", systemImage: "person.badge.minus")
                    }
                }
            }
        }
    }

    // MARK: - Actions

    private func reload() {
        let s = store
        releases = s.releases(limit: 50)
        artists = s.followedArtists()
        unseen = s.unseenCount()
    }

    private func followTypedArtist() {
        let clean = newArtistName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        store.follow(name: clean)
        newArtistName = ""
        addFieldFocused = false
        reload()
        model.showToast("Following \(clean)")
    }

    private func seedLibraryArtists() {
        let added = store.autoFollowLibraryArtists(limit: 25)
        reload()
        if added > 0 {
            model.showToast("Followed \(added) artist\(added == 1 ? "" : "s") from your library")
            if model.youtubeOn {
                Task { await checkForReleases() }
            }
        } else {
            model.showToast(artists.isEmpty ? "Play or like some songs first" : "Your top library artists are already followed")
        }
    }

    private func checkForReleases() async {
        guard !refreshing else { return }
        guard model.youtubeOn else {
            model.showToast("Turn on YouTube to check for new releases")
            return
        }
        refreshing = true
        let found = await store.refreshReleases(using: AppEnvironment.shared.data.music)
        refreshing = false
        reload()
        if found > 0 {
            model.showToast("Found \(found) new release\(found == 1 ? "" : "s")")
        } else {
            model.showToast("No new releases found")
        }
    }

    private func openRelease(_ item: NewReleaseItem) {
        if !item.seen {
            store.markSeen(id: item.id)
            reload()
        }
        if item.kind == "song" {
            Task {
                do {
                    let track = try await AppEnvironment.shared.data.music.track(videoId: item.id)
                    await player.playRadio(from: track)
                } catch {
                    model.showError(error)
                }
            }
        } else {
            model.push(.collection(id: item.id, title: item.title))
        }
    }
}
#endif
