import Foundation
import YTPCore

/// One shelf on Home with an id that never changes while it is on screen.
public struct HomeSection: Identifiable, Hashable, Sendable {
    public enum Source: String, Sendable { case personal, folder, feed }
    public let id: String
    public let source: Source
    public var shelf: Shelf
}

/// The ordered model behind Home. The order is fixed (web `Home.tsx`): personal shelves (Discover), the music folder
/// shelf, then the feed and its pages. Ids are `source:title`, with `#n` only for a repeated title within a source, so:
/// - ids are unique across sources (a LazyVStack with two children sharing an id, e.g. `\.offset` 0 in two ForEach
///   blocks, reuses one child's view and cached height for the other: shelves swapped places and left blank gaps);
/// - replacing a source with the same shelves keeps the same ids (views are kept, nothing re-lays out);
/// - a page is appended after the existing feed and never renames or moves an existing section.
public struct HomeSections: Hashable, Sendable {
    public private(set) var personal: [HomeSection] = []
    public private(set) var folder: HomeSection?
    public private(set) var feed: [HomeSection] = []

    /// Title of Home's own music-folder shelf (also the one `libraryHome()` builds for the YouTube-off feed).
    public static let folderTitle = "From your music folder"

    public init() {}

    /// Everything above the feed, in order.
    public var top: [HomeSection] { personal + (folder.map { [$0] } ?? []) }
    public var all: [HomeSection] { top + feed }

    public mutating func setPersonal(_ shelves: [Shelf]) {
        personal = Self.sections(shelves.nonEmptyShelves, source: .personal, existing: [])
    }

    public mutating func setFolder(_ shelf: Shelf?) {
        folder = [shelf].compactMap { $0 }.nonEmptyShelves.first.map { HomeSection(id: "folder", source: .folder, shelf: $0) }
    }

    /// Replaces the feed (first page, refresh). The YouTube-off feed's own music-folder shelf is left out: Home draws
    /// that one in its reserved slot above the feed, so it would otherwise appear twice.
    public mutating func setFeed(_ shelves: [Shelf]) {
        feed = Self.sections(shelves.filter { $0.title != Self.folderTitle }.nonEmptyShelves, source: .feed, existing: [])
    }

    /// Appends a page: existing sections keep their ids and positions.
    public mutating func appendFeed(_ page: [Shelf]) {
        feed += Self.sections(page.nonEmptyShelves, source: .feed, existing: feed)
    }

    static func sections(_ shelves: [Shelf], source: HomeSection.Source, existing: [HomeSection]) -> [HomeSection] {
        var used = Set(existing.map(\.id))
        return shelves.map { shelf in
            let base = "\(source.rawValue):\(shelf.title)"
            var id = base
            var n = 1
            while !used.insert(id).inserted { n += 1; id = "\(base)#\(n)" }
            return HomeSection(id: id, source: source, shelf: shelf)
        }
    }
}

extension Array where Element == HomeItem {
    /// One stable id per item: kind + videoId / playlistId / browseId (title as the last resort), with `#n` only for a
    /// true duplicate within the list.
    public var stableIDs: [String] {
        var used = Set<String>()
        return map { item in
            let key = item.videoId ?? item.track?.videoId ?? item.playlistId ?? item.browseId ?? "t:\(item.title)"
            let base = "\(item.kind.rawValue):\(key)"
            var id = base
            var n = 1
            while !used.insert(id).inserted { n += 1; id = "\(base)#\(n)" }
            return id
        }
    }
}

/// When Home asks for the next feed page: the end of the content is within `triggerDistance` screen heights of the
/// bottom of the visible area. Fed by `onScrollGeometryChange` (iOS 18+) and by an end-of-feed sentinel row that the
/// LazyVStack only realises when it is about to come on screen (all versions).
public enum HomePaging {
    /// In screen heights. Larger = earlier (more speculative requests), smaller = later.
    public static let triggerDistance: Double = 0.6

    /// The numbers are a `ScrollGeometry`'s, in content coordinates: `offset` = `contentOffset.y` (it is
    /// `-contentInsets.top` at the top), `container` = `containerSize.height` (the whole scroll view, insets included),
    /// `content` = `contentSize.height`, `insets` = `contentInsets.bottom` (safe area: tab bar + mini-player clearance).
    /// The bottom of the unobscured area is `offset + container - insets`; fully scrolled down it equals `content`.
    /// Content shorter than the screen is always near. No geometry yet (container 0) is never near.
    public static func isNearBottom(offset: Double, container: Double, content: Double, insets: Double) -> Bool {
        guard container > 0 else { return false }
        let visibleBottom = offset + container - insets
        return content - visibleBottom <= container * triggerDistance
    }

    /// The state guards: a token to load, nothing in flight (first page or a page), and no failed page waiting for
    /// its retry row.
    public static func canLoadMore(hasContinuation: Bool, loading: Bool, loadingMore: Bool, moreFailed: Bool) -> Bool {
        hasContinuation && !loading && !loadingMore && !moreFailed
    }

    /// The token after a page that was asked for with `token`: an empty page ends the feed, and so does a page that
    /// hands back the token it was asked with (it would load the same page again and again).
    public static func next(after token: String, shelves: Int, continuation: String?) -> String? {
        guard shelves > 0, let continuation, !continuation.isEmpty, continuation != token else { return nil }
        return continuation
    }
}

/// What the bottom of Home shows. Pure, so the end-of-feed rules are testable.
public enum HomeFooter: Equatable, Sendable {
    case none, loadingMore, retry, end

    /// `end` only once the feed has loaded, has shelves, has no continuation, and nothing is in flight or failed.
    public static func state(loadedOnce: Bool, loading: Bool, loadingMore: Bool, moreFailed: Bool,
                             hasContinuation: Bool, hasFeed: Bool, failed: Bool) -> HomeFooter {
        if loadingMore { return .loadingMore }
        if moreFailed { return .retry }
        if loadedOnce, !loading, !failed, hasFeed, !hasContinuation { return .end }
        return .none
    }
}
