import Foundation
import XCTest
@testable import ManagerKit

final class CloudflaredConnectorTests: XCTestCase {
    @MainActor func testOwnedOutputAndLeaseRetirement() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let run = root.appendingPathComponent("private")
        try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let helper = root.appendingPathComponent("fake-helper")
        try """
        #!/bin/bash
        printf '%s\\n' '{"message":"| https://first.trycloudflare.com |"}'
        while true; do sleep 0.1; done
        """.write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let connector = try CloudflaredConnector(helper: helper, directory: run,
            ingress: XCTUnwrap(URL(string: "https://127.0.0.1:1234")), ca: root.appendingPathComponent("ca.pem"))
        for _ in 0..<50 {
            if connector.origin != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(connector.origin?.absoluteString, "https://first.trycloudflare.com")
        XCTAssertTrue(connector.isRunning)
        let exited = await connector.waitForExit()
        XCTAssertTrue(exited)
        XCTAssertFalse(connector.isRunning)
    }

    @MainActor func testRemoteRouteDiagnosticsDoNotRequireAnInstantAnnouncement() async throws {
        for (message, expected) in [("Updated to new configuration", CloudflaredConnector.RouteStatus.applied),
                                    ("Failed to update ingress", .rejected)] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let run = root.appendingPathComponent("private")
            try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let helper = root.appendingPathComponent("fake-helper")
            try """
            #!/bin/bash
            printf '%s\\n' '{"message":"Registered tunnel connection","connection":"private-id"}'
            printf '%s\\n' '{"message":"\(message)","config":"DO-NOT-LOG private path and token"}'
            while true; do sleep .05; done
            """.write(to: helper, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
            let connector = try CloudflaredConnector(helper: helper, directory: run,
                ingress: XCTUnwrap(URL(string: "https://127.0.0.1:1234")),
                ca: root.appendingPathComponent("ca.pem"), token: "fixture-token")
            for _ in 0..<100 {
                if connector.routeStatus == expected { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(connector.routeStatus, expected)
            XCTAssertTrue(connector.registered)
            XCTAssertNil(connector.origin)
            XCTAssertFalse(connector.invalidAnnouncement)
            let exited = await connector.waitForExit()
            XCTAssertTrue(exited)
        }
    }
}
