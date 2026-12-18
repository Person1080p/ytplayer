// swift-tools-version: 6.0
//
// YTP Music for iOS. See docs/ARCHITECTURE.md.
//
// Targets:
//   CSQLite      system-library shim for libsqlite3 on Linux (iOS uses the SDK's SQLite3 module)
//   YTPCore      shared models, service contracts, platform abstractions, utilities (frozen; architect-owned)
//   YTPYouTube   InnerTube client, parsers, Google sign-in cookies, SAPISIDHASH, stream resolver   (agent A)
//   YTPData      SQLite data layer, queue, library, playlists, settings, profiles, imports,
//                Plex, Jellyfin, Last.fm, matching, recommendations, reporting                     (agent C)
//   YTPPlayback  Foundation-only playback logic: state machine, quality, audio cache, byte ranges   (agent B)
//   YTP          the iOS app (SwiftUI, AVFoundation, MediaPlayer, CarPlay, WebKit)                  (agents B + D)
//
// Every file in Sources/YTP is wrapped in `#if os(iOS)`, so plain `swift build` / `swift test`
// work on Linux and only the Foundation-only targets are compiled and tested there.

import PackageDescription

let package = Package(
    name: "YTP",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
        .watchOS(.v10),
    ],
    products: [
        // xtool: main app library product + WidgetKit / Control Center extension library product.
        .library(name: "YTP", targets: ["YTP"]),
        .library(name: "YTPWidgets", targets: ["YTPWidgets"]),
    ],
    targets: [
        // Linux: system SQLite via libsqlite3-dev. iOS: the SDK's `SQLite3` module (no dependency needed).
        .systemLibrary(
            name: "CSQLite",
            path: "Sources/CSQLite",
            pkgConfig: "sqlite3",
            providers: [.apt(["libsqlite3-dev"])]
        ),
        .target(name: "YTPCore"),
        .target(name: "YTPYouTube", dependencies: ["YTPCore"]),
        .target(
            name: "YTPData",
            dependencies: [
                "YTPCore",
                .target(name: "CSQLite", condition: .when(platforms: [.linux])),
            ]
        ),
        .target(name: "YTPPlayback", dependencies: ["YTPCore"]),
        .target(name: "YTPWidgetShared"),
        .target(
            name: "YTP",
            dependencies: ["YTPCore", "YTPYouTube", "YTPData", "YTPPlayback", "YTPWidgetShared"]
        ),
        .target(
            name: "YTPWidgets",
            dependencies: ["YTPWidgetShared"],
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "-e", "-Xlinker", "_main"], .when(platforms: [.iOS])),
            ]
        ),
        .target(
            name: "YTPMac",
            dependencies: ["YTPCore", "YTPYouTube", "YTPData", "YTPPlayback"]
        ),
        .target(
            name: "YTPWatch",
            dependencies: ["YTPCore"]
        ),

        .testTarget(name: "YTPCoreTests", dependencies: ["YTPCore"]),
        .testTarget(name: "YTPWidgetSharedTests", dependencies: ["YTPWidgetShared"]),
        .testTarget(name: "YTPYouTubeTests", dependencies: ["YTPYouTube", "YTPCore"], exclude: ["Fixtures"]),
        .testTarget(name: "YTPDataTests", dependencies: ["YTPData", "YTPCore"], exclude: ["Fixtures"]),
        .testTarget(name: "YTPIntegrationTests", dependencies: ["YTPCore", "YTPYouTube", "YTPData", "YTPPlayback"]),
        .testTarget(name: "YTPPlaybackTests", dependencies: ["YTPPlayback", "YTPCore"], exclude: ["Fixtures"]),
    ]
)
