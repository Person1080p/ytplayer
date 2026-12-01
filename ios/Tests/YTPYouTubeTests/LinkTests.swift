import Foundation
import Testing
@testable import YTPYouTube

@Suite struct LinkTests {
    @Test func table() {
        let cases: [(String, YouTubeLink?)] = [
            ("https://youtu.be/dQw4w9WgXcQ", .video(videoId: "dQw4w9WgXcQ", list: nil)),
            ("youtu.be/dQw4w9WgXcQ?t=10", .video(videoId: "dQw4w9WgXcQ", list: nil)),
            ("https://www.youtube.com/watch?v=dQw4w9WgXcQ&list=PLabc123", .video(videoId: "dQw4w9WgXcQ", list: "PLabc123")),
            ("https://music.youtube.com/watch?v=dQw4w9WgXcQ&list=RDAMVMdQw4w9WgXcQ", .video(videoId: "dQw4w9WgXcQ", list: nil)),
            ("m.youtube.com/shorts/dQw4w9WgXcQ", .video(videoId: "dQw4w9WgXcQ", list: nil)),
            ("https://www.youtube-nocookie.com/embed/dQw4w9WgXcQ", .video(videoId: "dQw4w9WgXcQ", list: nil)),
            ("https://youtube.com/live/dQw4w9WgXcQ", .video(videoId: "dQw4w9WgXcQ", list: nil)),
            ("https://youtube.com/v/dQw4w9WgXcQ", .video(videoId: "dQw4w9WgXcQ", list: nil)),
            ("HTTPS://WWW.YOUTUBE.COM/watch?v=dQw4w9WgXcQ", .video(videoId: "dQw4w9WgXcQ", list: nil)),
            ("https://music.youtube.com/playlist?list=PLxyz", .playlist(id: "PLxyz")),
            ("https://music.youtube.com/browse/MPREb_abc", .album(browseId: "MPREb_abc")),
            ("https://music.youtube.com/browse/VLPLxyz", .playlist(id: "PLxyz")),
            ("https://music.youtube.com/browse/UCabc", .artist(browseId: "UCabc")),
            ("https://www.youtube.com/channel/UCabc", .artist(browseId: "UCabc")),
            ("https://www.youtube.com/watch?v=short&list=PLq", .playlist(id: "PLq")),
            ("https://www.youtube.com/watch?list=RDxyz", .playlist(id: "RDxyz")),
            ("https://www.youtube.com/@someone", nil),
            ("https://example.com/watch?v=dQw4w9WgXcQ", nil),
            ("daft punk", nil),
            ("https://youtu.be/dQw4w9WgXcQ extra", nil),
            ("", nil),
            ("   ", nil),
            ("https://youtube.com/watch?v=dQw4w9WgXc!", nil),
        ]
        for (text, want) in cases { #expect(YouTubeLinks.parse(text) == want, "\(text)") }
    }
}
