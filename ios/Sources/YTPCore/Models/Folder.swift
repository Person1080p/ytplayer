import Foundation

/// One indexed file of the device music folder (spec-playback 4.2).
public struct FolderFileRow: Codable, Hashable, Sendable {
    /// Relative to the picked folder, `/`-separated.
    public var path: String
    /// `local_<16 hex>` (FNV-1a 64 of `primaryArtist|normalize(title)`).
    public var id: String
    public var title: String
    public var artist: String
    public var albumArtist: String?
    public var album: String?
    public var duration: Int?
    public var codec: String?
    public var size: Int64
    /// Modification time, unix milliseconds.
    public var mtime: Int64
    public var normTitle: String
    public var normArtist: String
    /// `"embedded"` | relative cover file path | nil.
    public var cover: String?
    /// false for formats AVPlayer can't play (ogg, oga, opus, webm).
    public var playable: Bool

    public init(path: String, id: String, title: String, artist: String, albumArtist: String? = nil, album: String? = nil,
                duration: Int? = nil, codec: String? = nil, size: Int64 = 0, mtime: Int64 = 0, normTitle: String = "",
                normArtist: String = "", cover: String? = nil, playable: Bool = true) {
        self.path = path; self.id = id; self.title = title; self.artist = artist; self.albumArtist = albumArtist
        self.album = album; self.duration = duration; self.codec = codec; self.size = size; self.mtime = mtime
        self.normTitle = normTitle; self.normArtist = normArtist; self.cover = cover; self.playable = playable
    }
}

/// A per-song choice for the music folder. Encoded as `{"mode":"picked","id":…}` / `{"mode":"off"}`.
public enum FolderPick: Codable, Hashable, Sendable {
    case picked(id: String)
    case off

    enum CodingKeys: String, CodingKey { case mode, id }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let mode = try c.decode(String.self, forKey: .mode)
        if mode == "picked" { self = .picked(id: try c.decode(String.self, forKey: .id)) } else { self = .off }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .picked(let id):
            try c.encode("picked", forKey: .mode)
            try c.encode(id, forKey: .id)
        case .off:
            try c.encode("off", forKey: .mode)
        }
    }
}

public struct FolderState: Codable, Hashable, Sendable {
    public enum State: String, Codable, Sendable { case none, ready, permission, repick }
    public var state: State
    public var name: String?
    public var tracks: Int
    public var scanning: Bool
    public var scanned: Int
    public var lastScanAt: Int?
    public var error: String?
    public init(state: State = .none, name: String? = nil, tracks: Int = 0, scanning: Bool = false, scanned: Int = 0,
                lastScanAt: Int? = nil, error: String? = nil) {
        self.state = state; self.name = name; self.tracks = tracks; self.scanning = scanning; self.scanned = scanned
        self.lastScanAt = lastScanAt; self.error = error
    }
}
