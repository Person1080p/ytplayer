#if os(iOS)
// UI smoke tests, run on the Mac mini's iOS Simulator by scripts/mac-ui-smoke.sh (not a SwiftPM target: SwiftPM has
// no UI-test targets, so the script compiles this file into an .xctest bundle and runs it with a hand-made
// XCTRunner host and .xctestrun). They need the network (Home and search come from YouTube Music).
//
//   testTapHomeSongPlays    tap the first song on Home (a song shelf, the one with "Play all"): the mini player
//                           must report "Playing". Catches a gesture that swallows the row's tap (1.0.60).
//   testTapSearchSongPlays  the same through a search result row.
//   testLockScreenNowPlaying play a link, lock the device: the lock screen must show the song (Now Playing).
//   testShortcutsPlayAction  the "Play YTP Music" App Shortcut is listed in Shortcuts and resumes a paused, quit YTP.
//
// Screenshots and the lock screen's accessibility tree go to $YTP_SMOKE_OUT (a Mac path; simulator processes see
// the Mac's file system).
import XCTest

final class YTPSmokeUITests: XCTestCase {
    private let outDir = ProcessInfo.processInfo.environment["YTP_SMOKE_OUT"] ?? NSTemporaryDirectory()

    override func setUp() {
        continueAfterFailure = false
    }

    private func launch(_ args: [String] = []) -> XCUIApplication {
        let app = XCUIApplication(bundleIdentifier: "com.ytp.music")
        app.launchArguments = args
        app.launch()
        return app
    }

    private func save(_ name: String, _ screenshot: XCUIScreenshot = XCUIScreen.main.screenshot()) {
        try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
        try? screenshot.pngRepresentation.write(to: URL(fileURLWithPath: outDir).appendingPathComponent("\(name).png"))
    }

    private func write(_ name: String, _ text: String) {
        try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
        try? text.write(to: URL(fileURLWithPath: outDir).appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    /// The mini player's play/pause button reports "Playing" (accessibilityValue) once a song is under way.
    private func assertPlaying(_ app: XCUIApplication, _ what: String, timeout: TimeInterval = 40) {
        let button = app.buttons.matching(NSPredicate(format: "label == 'Play/pause' AND value == 'Playing'")).firstMatch
        let ok = button.waitForExistence(timeout: timeout)
        save("\(what)-after-tap")
        XCTAssertTrue(ok, "\(what): no mini player reporting Playing within \(Int(timeout)) s")
    }

    /// A tap the way a finger makes it: down for a moment, not XCUITest's instant tap. 1.0.60's long-press gesture
    /// (with `onPressingChanged`) let an instant tap through but swallowed real ones.
    private func fingerTap(_ e: XCUIElement) {
        e.press(forDuration: 0.25)
    }

    func testTapHomeSongPlays() throws {
        let app = launch()
        // Only song shelves have "Play all"; the first card under it is a song.
        let playAll = app.buttons["Play all"].firstMatch
        var found = playAll.waitForExistence(timeout: 30) && playAll.isHittable
        for _ in 0..<8 where !found {
            app.swipeUp()
            found = playAll.exists && playAll.isHittable
        }
        guard found else { throw XCTSkip("Home has no song shelf right now") }
        if playAll.frame.maxY > app.frame.height * 0.6 { app.swipeUp(velocity: .slow) }
        // The shelf's first song: the leftmost hittable button just under the pill (a card or a song row).
        let top = playAll.frame.maxY
        let candidates = app.buttons.allElementsBoundByIndex.filter { e in
            let f = e.frame
            return f.minY > top && f.minY < top + 120 && f.width > 100 && f.height > 40 && e.label != "Play all"
        }
        guard let song = candidates.min(by: { $0.frame.minX < $1.frame.minX }), song.isHittable else {
            throw XCTSkip("no song under the Play all pill")
        }
        save("home-before-tap")
        write("home-tapped.txt", song.label)
        fingerTap(song)
        assertPlaying(app, "home")
    }

    func testTapSearchSongPlays() throws {
        let app = launch()
        app.tabBars.buttons["Search"].firstMatch.tap()
        let field = app.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText("rick astley never gonna give you up\n")
        // The first row of the "Songs" section (the results also have albums and videos, which navigate).
        // The section title, not the "Songs" filter chip at the top (same label, further right).
        let header = app.staticTexts.matching(NSPredicate(format: "label == 'Songs'")).firstMatch
        XCTAssertTrue(header.waitForExistence(timeout: 30), "no search results")
        sleep(2)
        let titles = app.staticTexts.matching(NSPredicate(format: "label == 'Songs'")).allElementsBoundByIndex
        guard let section = titles.first(where: { $0.frame.minX < 40 }) else {
            write("search-tree.txt", app.debugDescription)
            XCTFail("no Songs section in the results")
            return
        }
        let top = section.frame.maxY
        let rows = app.buttons.allElementsBoundByIndex.filter {
            $0.frame.minY > top && $0.frame.minY < top + 90 && $0.frame.width > 200 && !$0.label.isEmpty
        }
        guard let row = rows.min(by: { $0.frame.minY < $1.frame.minY }) else {
            write("search-tree.txt", app.debugDescription)
            XCTFail("no song row under Songs")
            return
        }
        save("search-before-tap")
        write("search-tapped.txt", row.label)
        fingerTap(row)
        assertPlaying(app, "search")
    }

    /// The App Intents metadata is in the app and the action works from a cold start: play a song, pause, quit
    /// YTP, then run "Play YTP Music" from Shortcuts (Library → Apps → YTP Music): YTP must be playing again.
    func testShortcutsPlayAction() throws {
        let app = launch(["-ytpOpenURL", "https://youtu.be/dQw4w9WgXcQ"])
        assertPlaying(app, "intent-setup", timeout: 60)
        sleep(6)
        // The mini player's button (the Now Playing panel has one too, off screen while it is closed).
        let screen = app.frame
        let toggle = app.buttons.matching(NSPredicate(format: "label == 'Play/pause'")).allElementsBoundByIndex.first {
            !$0.frame.isEmpty && screen.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY))
        }
        XCTAssertNotNil(toggle, "no visible play/pause button")
        toggle?.tap()
        let paused = app.buttons.matching(NSPredicate(format: "label == 'Play/pause' AND value == 'Paused'")).firstMatch
        XCTAssertTrue(paused.waitForExistence(timeout: 10), "couldn't pause")
        sleep(2)   // the queue position is saved
        app.terminate()

        let shortcuts = XCUIApplication(bundleIdentifier: "com.apple.shortcuts")
        shortcuts.launch()
        sleep(3)
        for label in ["Continue", "Not Now", "Get Started"] where shortcuts.buttons[label].exists {
            shortcuts.buttons[label].tap()
            sleep(1)
        }
        let back = shortcuts.buttons["BackButton"]
        if back.exists { back.tap(); sleep(2) }
        let ytp = shortcuts.buttons["YTP Music"].firstMatch
        if !ytp.waitForExistence(timeout: 5) { shortcuts.swipeUp() }
        save("shortcuts-0-library")
        XCTAssertTrue(ytp.waitForExistence(timeout: 10), "Shortcuts lists no YTP Music app shortcuts (no App Intents metadata?)")
        ytp.tap()
        sleep(2)
        save("shortcuts-1-ytp")
        write("shortcuts-1-ytp.txt", shortcuts.debugDescription)
        let action = shortcuts.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH[c] 'Play'")).firstMatch
        XCTAssertTrue(action.waitForExistence(timeout: 10), "no Play YTP Music shortcut on the YTP Music page")
        action.tap()
        sleep(12)
        save("shortcuts-2-ran")
        app.activate()
        assertPlaying(app, "intent", timeout: 40)
    }

    func testLockScreenNowPlaying() throws {
        let app = launch(["-ytpOpenURL", "https://youtu.be/dQw4w9WgXcQ"])
        assertPlaying(app, "link", timeout: 60)
        sleep(4)   // the thumbnail / cover reaches Now Playing
        save("lock-0-app")
        // XCUIDevice has no public lock button; the private selector is what Xcode's own tooling uses.
        XCUIDevice.shared.perform(NSSelectorFromString("pressLockButton"))
        sleep(3)
        save("lock-1-locked")
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        write("lock-springboard.txt", springboard.debugDescription)
        let title = springboard.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] 'Never Gonna'")).firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 10), "the lock screen shows no Now Playing for the song")
        // Wake and unlock again, so later tests start from the home screen.
        XCUIDevice.shared.perform(NSSelectorFromString("pressLockButton"))
        XCUIDevice.shared.press(.home)
    }
}
#endif
