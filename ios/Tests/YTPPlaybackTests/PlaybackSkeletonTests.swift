import Foundation
import Testing
import YTPCore
@testable import YTPPlayback

enum Fixture {
    static func url(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures").appendingPathComponent(name)
    }
    static func data(_ name: String) throws -> Data { try Data(contentsOf: url(name)) }
}

@Suite struct FixtureTests {
    @Test func fixturesLoad() throws {
        #expect(try Fixture.data("placeholder.json").count > 0)
    }
}
