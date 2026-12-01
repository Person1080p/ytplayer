import Foundation

/// The id formats used as `Track.videoId` (spec-server 0.4, spec-playback 6.6).
public enum MediaID {
    public static let plexPrefix = "plex_"
    public static let jellyfinPrefix = "jf_"
    public static let spotifyPrefix = "spotify_"
    public static let songPrefix = "song_"
    public static let localPrefix = "local_"

    /// 11 chars `[A-Za-z0-9_-]`.
    public static func isYouTubeId(_ id: String) -> Bool {
        id.utf8.count == 11 && id.utf8.allSatisfy(isIdByte)
    }

    /// `plex_<1-15 digits>`.
    public static func isPlexId(_ id: String) -> Bool {
        guard id.hasPrefix(plexPrefix) else { return false }
        let rest = id.dropFirst(plexPrefix.count)
        return (1...15).contains(rest.count) && rest.allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// `jf_<32 lowercase hex>`.
    public static func isJellyfinId(_ id: String) -> Bool {
        guard id.hasPrefix(jellyfinPrefix) else { return false }
        return isLowerHex(id.dropFirst(jellyfinPrefix.count), count: 32)
    }

    /// `spotify_<22 alnum>`.
    public static func isSpotifyId(_ id: String) -> Bool {
        guard id.hasPrefix(spotifyPrefix) else { return false }
        let rest = id.dropFirst(spotifyPrefix.count)
        return rest.count == 22 && rest.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    /// `song_<16 lowercase hex>`.
    public static func isSongId(_ id: String) -> Bool {
        id.hasPrefix(songPrefix) && isLowerHex(id.dropFirst(songPrefix.count), count: 16)
    }

    /// `local_<16 lowercase hex>`.
    public static func isLocalId(_ id: String) -> Bool {
        id.hasPrefix(localPrefix) && isLowerHex(id.dropFirst(localPrefix.count), count: 16)
    }

    /// Plex or Jellyfin only: never goes to YouTube.
    public static func isLibraryOnlyId(_ id: String) -> Bool { isPlexId(id) || isJellyfinId(id) }

    /// Matched to audio when it plays. Server definition: includes `local_` (the web's excludes it).
    public static func isDeferredId(_ id: String) -> Bool { isSpotifyId(id) || isSongId(id) || isLocalId(id) }

    /// The library that owns a library-only id (`plex_` → plex, `jf_` → jellyfin), nil otherwise.
    public static func ownLibrary(_ id: String) -> LibrarySourceId? {
        if isPlexId(id) { return .plex }
        if isJellyfinId(id) { return .jellyfin }
        return nil
    }

    /// `{source, itemId}` stripping `plex_` / `jf_` / `local_`.
    public static func libraryItem(_ id: String) -> (source: LibrarySourceId, itemId: String)? {
        if isPlexId(id) { return (.plex, String(id.dropFirst(plexPrefix.count))) }
        if isJellyfinId(id) { return (.jellyfin, String(id.dropFirst(jellyfinPrefix.count))) }
        if isLocalId(id) { return (.local, String(id.dropFirst(localPrefix.count))) }
        return nil
    }

    /// Stream/HLS id validation: every char `[A-Za-z0-9_-]`, length 1...40.
    public static func isValidAnyId(_ id: String) -> Bool {
        (1...40).contains(id.utf8.count) && id.utf8.allSatisfy(isIdByte)
    }

    private static func isIdByte(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || b == 0x2D || b == 0x5F
    }

    private static func isLowerHex(_ s: Substring, count: Int) -> Bool {
        s.utf8.count == count && s.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }
    }
}
