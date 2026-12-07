#if !os(iOS)   // uses Process (unavailable on iOS); opt-in live test anyway
import Foundation
import Testing
import YTPCore
import YTPData
import YTPPlayback
import YTPYouTube

/// The 2x length bug (ROUND2 item 1) against real YouTube files. Opt-in:
/// `YTP_LIVE=1 swift test --filter Mp4DurationLive`. With `YTP_MP4_OUT=<dir>` the downloaded files are kept there.
private let live = ProcessInfo.processInfo.environment["YTP_LIVE"] == "1"
private let outDir = ProcessInfo.processInfo.environment["YTP_MP4_OUT"]
private let mp4HTTP = URLSessionTransport()   // process-wide (FoundationNetworking dislikes sessions going away)

@Suite(.serialized, .enabled(if: live)) struct Mp4DurationLiveTests {
    var http: URLSessionTransport { mp4HTTP }

    func stack() throws -> YouTubeStack {
        let store = try DataStore(url: nil, clock: SystemClock())
        return YouTubeStack(http: http, settings: store.settings, secrets: InMemorySecretStore(), cache: store.responseCache,
                            clock: SystemClock(), random: SystemRandom(), changes: ChangeBroadcaster())
    }

    /// The whole file in ≤ 8 MiB pieces.
    func download(_ a: ResolvedAudio, limit: Int64 = .max) async throws -> Data {
        var out = Data()
        var total = a.contentLength ?? 0
        var start: Int64 = 0
        repeat {
            let end = total > 0 ? min(total, limit) - 1 : ByteRanges.chunkSize - 1
            for r in ByteRanges.chunks(from: start, to: max(start, end)) {
                var h = a.headers
                h["Range"] = ByteRanges.header(r)
                let resp = try await http.send(HTTPRequest(method: .get, url: a.url, headers: h))
                #expect(resp.status == 206)
                if total == 0, let cr = resp.headers.first(where: { $0.key.lowercased() == "content-range" })?.value,
                   let parsed = ByteRanges.contentRange(cr) { total = parsed.total }
                out.append(resp.body)
            }
            start = Int64(out.count)
        } while start < min(total, limit)
        return out
    }

    /// `ffprobe` duration and the md5 of the decoded audio (nil without ffmpeg).
    func probe(_ url: URL) -> (duration: Double, pcm: String)? {
        func run(_ tool: String, _ args: [String]) -> String? {
            let path = "/usr/bin/\(tool)"
            guard FileManager.default.isExecutableFile(atPath: path) else { return nil }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: path)
            p.arguments = args
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return nil }
            let out = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return String(decoding: out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let d = run("ffprobe", ["-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", url.path]).flatMap(Double.init),
              let md5 = run("ffmpeg", ["-v", "error", "-i", url.path, "-map", "0:a", "-f", "md5", "-"])
        else { return nil }
        return (d, md5)
    }

    func check(_ videoId: String, label: String, whole: Bool) async throws {
        let yt = try stack()
        let a = try await yt.streams.resolve(videoId: videoId, level: .high, options: .default)
        print("[mp4] \(label) \(videoId): itag \(a.itag) \(a.mime) length \(a.contentLength ?? -1) duration \(a.durationSeconds ?? -1)")
        #expect(a.itag == 140 || a.itag == 141)
        let total = try #require(a.contentLength)
        let bytes = try await download(a, limit: whole ? .max : 4 * 1024 * 1024)
        let dir = outDir.map { URL(fileURLWithPath: $0) } ?? FileManager.default.temporaryDirectory
        let info = try #require(Mp4Inspector.inspect(bytes))
        print("[mp4] boxes: \(info.tree)")
        print("[mp4] YouTube's header: mvhd \(info.movieDuration ?? -1) tkhd \(info.trackDuration ?? -1) mdhd \(info.mediaDuration ?? -1) mehd \(info.fragmentDuration.map { String($0) } ?? "none") moov samples \(info.moovSamples)")
        let idx = try #require(Mp4Index.parse(bytes))
        print("[mp4] sidx: \(idx.segments.count) fragments, \(idx.duration) s, media end \(idx.mediaEnd) of \(total)")
        #expect(idx.mediaEnd == total)
        if let d = a.durationSeconds { #expect(abs(idx.duration - d) < 0.05) }
        // Fixture for the unit tests: the header and index only (no audio).
        try bytes.prefix(Int(idx.indexEnd)).write(to: dir.appendingPathComponent("\(videoId).itag\(a.itag).head.bin"))

        // The fix, through the same gate the stream uses, fed in small pieces.
        var gate = Mp4HeaderGate(total: total)
        var have: Int64 = 0
        while !gate.isDecided, have < Int64(bytes.count) {
            have = min(Int64(bytes.count), have + 700)
            gate.update(available: have) { [UInt8](bytes.prefix($0)) }
        }
        let result = try #require(gate.result)
        let patch = try #require(result.patch)
        #expect(abs((result.duration ?? 0) - idx.duration) < 0.001)
        let fixed = gate.overlay(bytes, at: 0)
        #expect(fixed.count == bytes.count)
        let after = try #require(Mp4Inspector.inspect(fixed))
        print("[mp4] fixed header: \(after.tree.prefix(160))… mvhd \(after.movieDuration ?? -1) mehd \(after.fragmentDuration ?? -1)")
        #expect(after.movieDuration == 0 && after.trackDuration == 0 && after.mediaDuration == 0)
        #expect(abs((after.fragmentDuration ?? 0) - idx.duration) < 0.001)
        #expect(Mp4Index.parse(fixed) == idx)
        #expect(fixed.suffix(from: Int(patch.end)) == bytes.suffix(from: Int(patch.end)))
        guard whole else { return }

        let originalURL = dir.appendingPathComponent("\(videoId).itag\(a.itag).m4a")
        let fixedURL = dir.appendingPathComponent("\(videoId).itag\(a.itag).fixed.m4a")
        try bytes.write(to: originalURL)
        try bytes.write(to: fixedURL)
        // The on-disk repair (cache copies) gives the same bytes, and a second run changes nothing.
        let repaired = try #require(Mp4FileRepair.repair(fixedURL))
        #expect(repaired.patch == patch)
        #expect(try Data(contentsOf: fixedURL) == fixed)
        #expect(Mp4FileRepair.repair(fixedURL)?.patch == nil)
        if let before = probe(originalURL), let now = probe(fixedURL) {
            print("[mp4] ffprobe: YouTube's \(before.duration) s, fixed \(now.duration) s; decoded audio identical: \(before.pcm == now.pcm)")
            #expect(abs(now.duration - idx.duration) < 0.05)
            #expect(before.pcm == now.pcm)
        }
    }

    @Test func fourMinuteSong() async throws {
        try await check("dQw4w9WgXcQ", label: "song", whole: true)
    }

    /// An hour-long mix: the index is long (hundreds of fragments); only the head is fetched.
    @Test func hourLongMix() async throws {
        let yt = try stack()
        let found = try await yt.api.searchVideos("1 hour lofi mix", limit: 20)
        let mix = try #require(found.first { ($0.duration ?? 0) >= 3000 && ($0.duration ?? 0) <= 7800 })
        print("[mp4] mix: \(mix.videoId) \(mix.title) (\(mix.duration ?? 0) s)")
        try await check(mix.videoId, label: "mix", whole: false)
    }
}
#endif
