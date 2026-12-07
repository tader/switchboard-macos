import Foundation
import XCTest
@testable import ManagerKit

final class OwnerConsoleWindowTests: XCTestCase {
    @MainActor func testCapabilityRequiresCurrentReadyStatus() {
        let settings = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("settings.json")
        let manager = Manager(settingsURL: settings)
        manager.phase = "Running"
        func status(_ fields: String) {
            manager.receive(Data(("{\"event\":\"status\",\"attention\":0," + fields + "}\n").utf8))
        }

        status("\"ready\":true")
        XCTAssertTrue(manager.canOpenBrowser)
        XCTAssertFalse(manager.canOpenOwnerConsole)
        status("\"ready\":false,\"ownerConsoleV1\":true")
        XCTAssertFalse(manager.canOpenOwnerConsole)
        status("\"ready\":true,\"ownerConsoleV1\":true")
        XCTAssertTrue(manager.canOpenOwnerConsole)
        manager.expireStatus(now: Date().addingTimeInterval(10))
        XCTAssertFalse(manager.canOpenOwnerConsole)
    }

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
