#if os(iOS)
import SwiftUI
import YTPCore
import YTPData

/// How a Home/Search/Artist item navigates (`itemLink`, spec-ui 1.3).
func itemRoute(_ item: HomeItem) -> Route? {
    if item.track != nil { return nil }
    if item.kind == .artist {
        if let id = item.browseId { return .artist(id: id) }
        return .artistByName(item.title)
    }
    if let id = item.playlistId ?? item.browseId { return .collection(id: id, title: item.title) }
    return nil
}

/// Card (spec-ui 3.4): cover, two-line title and subtitle. Songs play; everything else navigates.
struct HomeCard: View {
    let item: HomeItem
    var width: CGFloat = 148
    /// Overrides the default "start radio from that song".
    var onPlay: (() -> Void)?
    @Environment(PlayerEngine.self) private var player

    var body: some View {
        let isArtist = item.kind == .artist
        if let route = itemRoute(item) {
            NavigationLink(value: route) { card(isArtist) }.buttonStyle(.pressScale)
        } else {
            card(isArtist)
                .pressMenu(track: item.track, pressScale: Motion.pressScale) {
                    if let onPlay { onPlay() } else if let t = item.track { Task { await player.playRadio(from: t) } }
                }
                .trackContextMenu(item.track)
        }
    }

    private func card(_ isArtist: Bool) -> some View {
        VStack(alignment: isArtist ? .center : .leading, spacing: 6) {
            CoverView(src: item.thumbnail, size: width, round: isArtist, videoId: item.track?.videoId, radius: 8, track: item.track)
            Text(item.title).font(.ytp(14, .semibold)).foregroundStyle(Theme.text).lineLimit(2)
                .multilineTextAlignment(isArtist ? .center : .leading)
            // Directly under the title, like Spotify/YouTube Music/Apple Music. The row is a non-lazy HStack, so its height
            // (the tallest card) is known before it is drawn and cards of different heights cannot make the shelf jump.
            Text(item.subtitle).font(.ytp(12)).foregroundStyle(Theme.muted).lineLimit(1)
                .multilineTextAlignment(isArtist ? .center : .leading)
        }
        .frame(width: width, alignment: isArtist ? .center : .leading)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }
}

/// Shelf: h2 + buttons + horizontal cards (spec-ui 3.4).
struct ShelfView: View {
    let title: String
    let items: [HomeItem]
    var moreRoute: Route?
    /// Set for list-style shelves: songs as rows in a horizontally paged grid.
    var rows: Int?
    @Environment(PlayerEngine.self) private var player

    private var songTracks: [Track]? {
        let tracks = items.compactMap(\.track)
        return tracks.count == items.count && tracks.count > 1 ? tracks : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                SectionTitle(title).lineLimit(1)
                Spacer(minLength: 8)
                if let songs = songTracks {
                    Button { Task { await player.play(tracks: songs, startingAt: 0) } } label: {
                        Label("Play all", systemImage: "play.fill").labelStyle(.titleAndIcon)
                    }.buttonStyle(.pill(small: true))
                }
                if let moreRoute {
                    NavigationLink(value: moreRoute) { Text("See all") }.buttonStyle(.pill(small: true))
                }
            }
            // One line, same height with or without the pills, whatever the title length.
            .frame(minHeight: 32)
            if let rows, rows > 0, songTracks != nil {
                songGrid(rows: rows)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    // Plain HStack, not Lazy: a LazyHStack reports an estimated height until its children are realised,
                    // which left a large blank gap under the shelf that collapsed on scroll. Shelves are short.
                    HStack(alignment: .top, spacing: 14) {
                        // Stable per-item ids (videoId / playlistId / browseId, `#n` only for real duplicates).
                        ForEach(Array(zip(items.indices, items.stableIDs)), id: \.1) { i, _ in
                            HomeCard(item: items[i], onPlay: playHandler(i))
                                .shelfScrollTransition()
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 6)
                }
            }
        }
        .padding(.top, 8).padding(.bottom, 26)
    }

    /// Columns of `rows` song rows, one column a little narrower than the screen so the next one peeks in.
    private func songGrid(rows: Int) -> some View {
        let columns = stride(from: 0, to: items.count, by: rows).map { Array($0..<min($0 + rows, items.count)) }
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: 16) {
                ForEach(columns, id: \.first) { col in
                    VStack(spacing: 4) {
                        ForEach(col, id: \.self) { i in
                            if let t = items[i].track {
                                Button { playHandler(i)?() } label: {
                                    HStack(spacing: 10) {
                                        CoverView(src: t.thumbnail, size: 48, round: false, videoId: t.videoId, radius: 6, track: t)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(t.title).font(.ytp(14, .semibold)).foregroundStyle(Theme.text).lineLimit(1)
                                            Text(t.artist).font(.ytp(12)).foregroundStyle(Theme.muted).lineLimit(1)
                                        }
                                        Spacer(minLength: 0)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .pressMenu(track: t) { playHandler(i)?() }
                                .trackContextMenu(t)
                            }
                        }
                    }
                    .frame(width: 300, height: columnHeight, alignment: .topLeading)
                }
            }
            .padding(.bottom, 6)
        }
        .frame(height: columnHeight + 6)
    }

    /// Every column is exactly `rows` song rows of 48 pt with 4 pt gaps, even when the last one is short.
    private var columnHeight: CGFloat { CGFloat(rows ?? 0) * 48 + CGFloat(max(0, (rows ?? 0) - 1)) * 4 }

    private func playHandler(_ index: Int) -> (() -> Void)? {
        guard let songs = songTracks else { return nil }
        return { Task { await player.play(tracks: songs, startingAt: index) } }
    }
}

extension View {
    /// Band behind the status bar so scrolled content never collides with the clock/battery text: on iOS 26+ a
    /// soft fade from the page colour (like the system scroll edge effect), a material band before.
    @ViewBuilder
    func statusBarBackdrop() -> some View {
        if #available(iOS 26.0, *) {
            overlay(alignment: .top) {
                Color.clear.frame(height: 14)
                    .background(LinearGradient(colors: [Theme.bg, Theme.bg.opacity(0.85), Theme.bg.opacity(0)],
                                               startPoint: .top, endPoint: .bottom), ignoresSafeAreaEdges: .top)
                    .allowsHitTesting(false)
            }
        } else {
            overlay(alignment: .top) {
                Color.clear.frame(height: 0)
                    .background(.ultraThinMaterial, ignoresSafeAreaEdges: .top)
                    .allowsHitTesting(false)
            }
        }
    }
}

struct CardGrid: View {
    let items: [HomeItem]
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 14, alignment: .top)], alignment: .leading, spacing: 18) {
            ForEach(Array(zip(items, items.stableIDs)), id: \.1) { item, _ in HomeCard(item: item, width: 140) }
        }
    }
}

/// Action buttons shared by Collection / Playlists / Library: Play, Shuffle, Queue all.
struct PlayActions: View {
    let tracks: [Track]
    @Environment(PlayerEngine.self) private var player
    var body: some View {
        Button { Task { await player.play(tracks: tracks, startingAt: 0) } } label: {
            Label("Play", systemImage: "play.fill")
        }.buttonStyle(.glassCapsule(prominent: true)).disabled(tracks.isEmpty)
        Button { Task { await player.play(tracks: tracks.shuffled(), startingAt: 0) } } label: {
            Label("Shuffle", systemImage: "shuffle")
        }.buttonStyle(.glassCapsule()).disabled(tracks.isEmpty)
        Button {
            Task { await player.enqueue(tracks, at: .end) }
        } label: { Label("Queue all", systemImage: "list.bullet") }
            .buttonStyle(.glassCapsule()).disabled(tracks.isEmpty)
    }
}

/// Wrapping row of buttons.
struct FlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(width: proposal.width ?? .infinity, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = arrange(width: bounds.width, subviews: subviews)
        for (i, p) in result.points.enumerated() {
            subviews[i].place(at: CGPoint(x: bounds.minX + p.x, y: bounds.minY + p.y), proposal: .unspecified)
        }
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> (size: CGSize, points: [CGPoint]) {
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0, maxW: CGFloat = 0
        var points: [CGPoint] = []
        for sub in subviews {
            let s = sub.sizeThatFits(.unspecified)
            if x > 0, x + s.width > width { x = 0; y += rowH + spacing; rowH = 0 }
            points.append(CGPoint(x: x, y: y))
            x += s.width + spacing
            rowH = max(rowH, s.height)
            maxW = max(maxW, x - spacing)
        }
        return (CGSize(width: maxW, height: y + rowH), points)
    }
}

struct FlowRow<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View { FlowLayout { content }.frame(maxWidth: .infinity, alignment: .leading) }
}
#endif
