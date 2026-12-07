import Foundation
import XCTest
@testable import ManagerKit

final class OwnerConsoleWindowTests: XCTestCase {
    func testBootstrapRejectsNonLoopbackAndAmbiguousOrigins() {
        let now = Date()
        for origin in [
            "https://127.0.0.1:19000", "http://localhost:19000", "http://127.0.0.1",
            "http://127.0.0.1:19000/", "http://127.0.0.1:19000?proof=discard",
            "http://user@127.0.0.1:19000", "http://127.0.0.1:0",
        ] {
            XCTAssertNil(OwnerConsoleBootstrap(windowID: "window", origin: origin, challenge: "proof",
                                               expiresAt: now.addingTimeInterval(60), now: now))
        }
        XCTAssertNil(OwnerConsoleBootstrap(windowID: "window", origin: "http://127.0.0.1:19000",
                                           challenge: "proof", expiresAt: now, now: now))
    }

    func testNavigationUsesExactOrigin() throws {
        let bootstrap = try XCTUnwrap(OwnerConsoleBootstrap(windowID: "window", origin: "http://127.0.0.1:19000",
                                                           challenge: "proof", expiresAt: Date().addingTimeInterval(60)))
        XCTAssertTrue(bootstrap.allowsNavigation(to: URL(string: "http://127.0.0.1:19000/connections")!))
        XCTAssertFalse(bootstrap.allowsNavigation(to: URL(string: "http://127.0.0.1:19001/connections")!))
        XCTAssertFalse(bootstrap.allowsNavigation(to: URL(string: "http://user@127.0.0.1:19000/connections")!))
    }
}
