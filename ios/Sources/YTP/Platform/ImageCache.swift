#if os(iOS)
import Foundation
import UIKit
import YTPCore

/// Remote artwork: memory `NSCache` plus a disk cache keyed by SHA-256 of the URL, 30 days / ~800 items (spec-ui 2.5).
actor ImageCache {
    static let shared = ImageCache()

    private let memory = NSCache<NSString, UIImage>()
    private let directory: URL
    private var inflight: [URL: Task<UIImage?, Never>] = [:]
    private let maxItems = 800
    private let maxAge: TimeInterval = 30 * 86400
    private var pruned = false

    init() {
        directory = AppPaths(base: AppPaths.defaultBase()).artwork
        memory.countLimit = 300
    }

    func image(for url: URL) async -> UIImage? {
        if url.isFileURL { return UIImage(contentsOfFile: url.path) }
        let key = Digest.sha256Hex(url.absoluteString)
        if let hit = memory.object(forKey: key as NSString) { return hit }
        if let task = inflight[url] { return await task.value }
        let dir = directory
        let task = Task<UIImage?, Never> {
            await Self.load(url: url, key: key, directory: dir)
        }
        inflight[url] = task
        let image = await task.value
        inflight[url] = nil
        if let image { memory.setObject(image, forKey: key as NSString) }
        pruneOnce()
        return image
    }

    private static func load(url: URL, key: String, directory: URL) async -> UIImage? {
        let file = directory.appendingPathComponent(key + ".img")
        if let data = try? Data(contentsOf: file), let img = UIImage(data: data) {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
            return img
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true,
              let img = UIImage(data: data) else { return nil }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
        return img
    }

    /// Drops files older than 30 days and the oldest beyond ~800.
    private func pruneOnce() {
        guard !pruned else { return }
        pruned = true
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        var dated: [(URL, Date)] = files.map { f in
            (f, (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
        }
        let cutoff = Date().addingTimeInterval(-maxAge)
        for (f, d) in dated where d < cutoff { try? fm.removeItem(at: f) }
        dated = dated.filter { $0.1 >= cutoff }.sorted { $0.1 > $1.1 }
        if dated.count > maxItems { for (f, _) in dated[maxItems...] { try? fm.removeItem(at: f) } }
    }
}
#endif
