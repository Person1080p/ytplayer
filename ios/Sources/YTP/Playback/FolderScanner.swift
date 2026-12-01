#if os(iOS)
import AVFoundation
import Foundation
import UIKit
import YTPCore
import YTPData
import YTPPlayback

/// Scans the picked music folder (spec-playback 4.2): enumerates every file, re-reads only new/changed ones by
/// `(size, mtime)`, tags with AVFoundation (falling back to `Matching.fromPath`), cover files and embedded art
/// (≤ 600 px JPEG at `folder-art/<local id>.jpg`, where `ArtworkResolver` looks for `ytp-folder://<id>`),
/// iCloud placeholders (download started, unplayable until they arrive), progress every 25 files, batched writes.
struct FolderScanner {
    let root: URL
    let index: any FolderIndexStore
    let artDirectory: URL
    /// Top-level folders of `root` to read (the app's Documents: Music, Cache); nil reads everything.
    var includedTopLevel: Set<String>?
    let progress: @Sendable (Int) async -> Void

    struct Result { var tracks: Int; var error: String? }

    func scan() async -> Result {
        let fm = FileManager.default
        try? fm.createDirectory(at: artDirectory, withIntermediateDirectories: true)
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .isUbiquitousItemKey,
                                      .ubiquitousItemDownloadingStatusKey]
        Self.coordinatedTouch(root)   // lets iCloud Drive / file providers get the folder ready before it is listed
        guard let walker = fm.enumerator(at: root, includingPropertiesForKeys: keys, options: [], errorHandler: { _, _ in true }) else {
            return Result(tracks: index.rows().count, error: "The music folder can't be read. Pick it again.")
        }
        let rootPath = root.standardizedFileURL.path
        var seen: [FolderScanRules.SeenFile] = []
        var covers: [String: String] = [:]
        var evicted: Set<String> = []
        var looked = 0
        while let url = walker.nextObject() as? URL {
            if Task.isCancelled { break }
            let name = url.lastPathComponent
            let values = try? url.resourceValues(forKeys: Set(keys))
            if let real = FolderMode.placeholderTarget(name) {
                // Older iCloud placeholder (`.Song.mp3.icloud`): start the download, index it under its real name.
                let target = url.deletingLastPathComponent().appendingPathComponent(real)
                try? fm.startDownloadingUbiquitousItem(at: url)
                let rel = Self.relative(target, rootPath: rootPath)
                if FolderScanRules.isAudio(real), FolderMode.isIncluded(relativePath: rel, topLevel: includedTopLevel) {
                    evicted.insert(rel)
                    seen.append(.init(path: rel, size: 0, mtime: 0))
                }
                continue
            }
            if FolderScanRules.isHidden(name) {
                if values?.isDirectory == true { walker.skipDescendants() }
                continue
            }
            let rel = Self.relative(url, rootPath: rootPath)
            if values?.isDirectory == true {
                if let top = includedTopLevel, !rel.contains("/"), !top.contains(rel) { walker.skipDescendants() }
                continue
            }
            if !FolderMode.isIncluded(relativePath: rel, topLevel: includedTopLevel) { continue }
            if FolderScanRules.isCoverFile(name) {
                let dir = FolderScanRules.directory(of: rel)
                if covers[dir] == nil { covers[dir] = rel }
                continue
            }
            guard FolderScanRules.isAudio(name) else { continue }
            var mtime = Int64(((values?.contentModificationDate ?? .distantPast).timeIntervalSince1970 * 1000).rounded())
            if values?.isUbiquitousItem == true, values?.ubiquitousItemDownloadingStatus != .current {
                evicted.insert(rel)
                try? fm.startDownloadingUbiquitousItem(at: url)
                mtime = 0   // re-read on the next scan once it's here
            }
            seen.append(.init(path: rel, size: Int64(values?.fileSize ?? 0), mtime: mtime))
            looked += 1
            if looked % FolderScanRules.progressEvery == 0 { await progress(looked) }
        }
        let existing = index.rows()
        let plan = FolderScanRules.plan(seen: seen, index: existing, coversByDir: covers)
        if !plan.removed.isEmpty { index.remove(paths: plan.removed) }
        if !plan.coverUpdates.isEmpty {
            index.upsert(plan.coverUpdates)
            for row in plan.coverUpdates { writeCoverArt(row) }
        }
        let byPath = Dictionary(seen.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        var batch: [FolderFileRow] = []
        var done = plan.unchanged
        for rel in plan.reread {
            if Task.isCancelled { break }
            guard let f = byPath[rel] else { continue }
            let row = await read(rel, file: f, covers: covers, evicted: evicted.contains(rel))
            batch.append(row)
            done += 1
            if batch.count >= FolderScanRules.batchSize {
                index.upsert(batch)
                batch = []
            }
            if done % FolderScanRules.progressEvery == 0 { await progress(looked) }
        }
        if !batch.isEmpty { index.upsert(batch) }
        return Result(tracks: index.rows().count, error: nil)
    }

    /// Coordinated read of the folder itself: the file coordinator makes a cloud provider materialise it.
    static func coordinatedTouch(_ url: URL) {
        var error: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [.withoutChanges], error: &error) { _ in }
    }

    /// Coordinated read of a small file (cover art), starting the download first when it is an iCloud placeholder.
    static func coordinatedData(_ url: URL) -> Data? {
        try? FileManager.default.startDownloadingUbiquitousItem(at: url)
        var result: Data?
        var error: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [], error: &error) { readable in
            result = try? Data(contentsOf: readable)
        }
        return result
    }

    static func relative(_ url: URL, rootPath: String) -> String {
        let p = url.standardizedFileURL.path
        guard p.hasPrefix(rootPath) else { return url.lastPathComponent }
        return String(p.dropFirst(rootPath.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    /// One file → index row (tags, else the path guess).
    private func read(_ rel: String, file: FolderScanRules.SeenFile, covers: [String: String], evicted: Bool) async -> FolderFileRow {
        let guess = Matching.fromPath(rel)
        var title = guess.title
        var artist = guess.artist ?? ""
        var album = guess.album
        var albumArtist: String?
        var duration: Int?
        var codec: String? = FolderScanRules.ext(rel)
        var art: Data?
        let playable = FolderScanRules.isPlayable(rel) && !evicted
        if playable {
            let asset = AVURLAsset(url: root.appendingPathComponent(rel))
            if let common = try? await asset.load(.commonMetadata) {
                if let t = await Self.string(common, .commonIdentifierTitle), !t.isEmpty { title = t }
                if let a = await Self.string(common, .commonIdentifierArtist), !a.isEmpty { artist = a }
                if let al = await Self.string(common, .commonIdentifierAlbumName), !al.isEmpty { album = al }
                art = await Self.data(common, .commonIdentifierArtwork)
            }
            if let all = try? await asset.load(.metadata) {
                let ids: [AVMetadataIdentifier] = [.iTunesMetadataAlbumArtist, .id3MetadataBand]
                for id in ids {
                    if let aa = await Self.string(all, id), !aa.isEmpty { albumArtist = aa; break }
                }
            }
            if artist.isEmpty, let aa = albumArtist { artist = aa }
            if let d = try? await asset.load(.duration), d.seconds.isFinite, d.seconds > 0 { duration = Int(d.seconds.rounded()) }
            if let track = try? await asset.loadTracks(withMediaType: .audio).first,
               let formats = try? await track.load(.formatDescriptions), let f = formats.first {
                codec = Self.codecName(CMFormatDescriptionGetMediaSubType(f)) ?? codec
            }
        }
        if artist.isEmpty { artist = "Unknown artist" }
        let id = Matching.localId(artist: artist, title: title)
        var cover: String? = FolderScanRules.cover(forFileIn: FolderScanRules.directory(of: rel), coversByDir: covers)
        if let art, Self.writeJPEG(art, to: artDirectory.appendingPathComponent(id + ".jpg")) {
            cover = "embedded"
        }
        let row = FolderFileRow(path: rel, id: id, title: title, artist: artist, albumArtist: albumArtist, album: album,
                                duration: duration, codec: codec, size: file.size, mtime: file.mtime,
                                normTitle: Matching.normalize(title), normArtist: Matching.primaryArtist(artist),
                                cover: cover, playable: playable)
        if cover != nil && cover != "embedded" { writeCoverArt(row) }
        return row
    }

    /// Copies (downscaled) the folder's cover file to `<id>.jpg` so `ytp-folder://<id>` resolves.
    private func writeCoverArt(_ row: FolderFileRow) {
        let dest = artDirectory.appendingPathComponent(row.id + ".jpg")
        guard let cover = row.cover, cover != "embedded" else {
            if row.cover == nil { try? FileManager.default.removeItem(at: dest) }
            return
        }
        guard let data = Self.coordinatedData(root.appendingPathComponent(cover)) else { return }
        _ = Self.writeJPEG(data, to: dest)
    }

    static func writeJPEG(_ data: Data, to url: URL) -> Bool {
        guard let image = UIImage(data: data) else { return false }
        let maxSide: CGFloat = 600
        let size = image.size
        let scale = min(1, maxSide / max(size.width, size.height, 1))
        let target = CGSize(width: max(1, (size.width * scale).rounded()), height: max(1, (size.height * scale).rounded()))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let out = UIGraphicsImageRenderer(size: target, format: format).image { _ in image.draw(in: CGRect(origin: .zero, size: target)) }
        guard let jpeg = out.jpegData(compressionQuality: 0.85) else { return false }
        return (try? jpeg.write(to: url, options: .atomic)) != nil
    }

    static func string(_ items: [AVMetadataItem], _ id: AVMetadataIdentifier) async -> String? {
        guard let item = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: id).first else { return nil }
        return (try? await item.load(.stringValue))?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func data(_ items: [AVMetadataItem], _ id: AVMetadataIdentifier) async -> Data? {
        guard let item = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: id).first else { return nil }
        return try? await item.load(.dataValue)
    }

    static func codecName(_ subtype: FourCharCode) -> String? {
        switch subtype {
        case kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2: return "aac"
        case kAudioFormatAppleLossless: return "alac"
        case kAudioFormatMPEGLayer3: return "mp3"
        case kAudioFormatFLAC: return "flac"
        case kAudioFormatLinearPCM: return "pcm"
        case kAudioFormatOpus: return "opus"
        default: return nil
        }
    }
}
#endif
