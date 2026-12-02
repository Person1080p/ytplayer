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

/// When Home asks for the next feed page. One trigger only: the end of the content is within `triggerDistance`
/// screen heights of the bottom of the viewport (roughly when the last shelf is fully on screen).
public enum HomePaging {
    /// In screen heights. Larger = earlier (more speculative requests), smaller = later.
    public static let triggerDistance: Double = 0.6

    /// `contentBottom` is the bottom of the content in the scroll view's visible coordinate space, so
    /// `contentBottom - viewport` is how much content is left below the screen.
    public static func shouldLoad(contentBottom: Double, viewport: Double) -> Bool {
        viewport > 0 && contentBottom - viewport < viewport * triggerDistance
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
