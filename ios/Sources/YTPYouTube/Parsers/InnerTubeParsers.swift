import Foundation
import YTPCore

/// Public facade over the pure InnerTube parsers (spec-server 2.4-2.10). Implementations live in
/// `JSONWalk`, `RowParsers` and `PageParsers`.
public enum InnerTubeParsers {
    public static func parseShelves(_ v: JSONValue) -> [Shelf] { PageParsers.parseShelves(v) }
    public static func parseSearch(_ v: JSONValue) -> SearchResults { PageParsers.parseSearch(v) }
    public static func parseArtist(_ v: JSONValue, id: String) -> ArtistPage? { PageParsers.parseArtist(v, id: id) }
    public static func parsePanelItems(_ v: JSONValue) -> [Track] { PageParsers.parsePanelItems(v) }
    public static func parseResponsiveItems(_ v: JSONValue) -> [Track] { PageParsers.parseResponsiveItems(v) }
    public static func headerInfo(_ v: JSONValue) -> HeaderInfo { PageParsers.headerInfo(v) }
    public static func parseDuration(_ s: String) -> Int? { JSONWalk.parseDuration(s) }
    public static func upscaleThumb(_ url: String) -> String { JSONWalk.upscaleThumb(url) }
    public static func listContinuation(_ v: JSONValue) -> String? { PageParsers.listContinuation(v) }
    public static func feedContinuation(_ v: JSONValue) -> String? { PageParsers.feedContinuation(v) }
    public static func findContinuation(_ v: JSONValue) -> String? { PageParsers.findContinuation(v) }

    /// `PLabc` → `VLPLabc`; `VL…`, `MPRE…`, `FE…` unchanged.
    public static func playlistBrowseId(_ id: String) -> String {
        id.hasPrefix("VL") || id.hasPrefix("MPRE") || id.hasPrefix("FE") ? id : "VL" + id
    }
}
