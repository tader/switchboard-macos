import AppKit
import XCTest
@testable import ManagerKit

final class PublicSharingClipboardTests: XCTestCase {
    @MainActor func testEveryVerifiedEndpointWritesItsFullValueToNativePasteboard() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let bytes = Data("""
        {
            "web":"https://switchboard.example.com/",
            "api":"https://switchboard.example.com/api",
            "mcp":"https://switchboard.example.com/mcp"
        }
        """.utf8)
        let urls = try JSONDecoder().decode(PublicSharingReply.URLs.self, from: bytes)
        for (endpoint, path) in [(urls.web, "/"), (urls.api, "/api"), (urls.mcp, "/mcp")] {
            XCTAssertTrue(PublicSharingSettings.copy(endpoint, to: board))
            XCTAssertEqual(board.string(forType: .string), "https://switchboard.example.com" + path)
        }
    }
}
