import Foundation
import XCTest
@testable import ManagerKit

final class CloudflaredConnectorTests: XCTestCase {
    @MainActor func testUnknownProvisioningFailureKeepsGenericFeedback() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let run = root.appendingPathComponent("private")
        try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let helper = root.appendingPathComponent("fake-helper")
        try """
        #!/bin/bash
        printf '%s' 'quick tunnel provisioning failed with status 503: synthetic refusal'
        exit 1
        """.write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let connector = try CloudflaredConnector(helper: helper, directory: run,
            ingress: XCTUnwrap(URL(string: "https://127.0.0.1:1234")), ca: root.appendingPathComponent("ca.pem"))
        for _ in 0..<100 {
            if connector.hasExitDetails { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(connector.hasExitDetails)
        XCTAssertFalse(connector.rateLimited)
        XCTAssertNil(connector.failureMessage)
        let exited = await connector.waitForExit()
        XCTAssertTrue(exited)
    }

    @MainActor func testTerminalRateLimitIsAvailableAtExitWithoutTrailingNewline() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let run = root.appendingPathComponent("private")
        try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let helper = root.appendingPathComponent("fake-helper")
        try """
        #!/bin/bash
        printf '%s' 'quick tunnel provisioning failed with status 429: synthetic refusal'
        exit 1
        """.write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let connector = try CloudflaredConnector(helper: helper, directory: run,
            ingress: XCTUnwrap(URL(string: "https://127.0.0.1:1234")), ca: root.appendingPathComponent("ca.pem"))
        var exits = 0
        connector.onExit = {
            exits += 1
            XCTAssertTrue(connector.rateLimited)
            XCTAssertTrue(connector.failureMessage?.contains("Wait a few minutes") == true)
            XCTAssertFalse(connector.failureMessage?.contains("synthetic refusal") == true)
        }
        for _ in 0..<100 {
            if exits > 0 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(exits, 1)
        XCTAssertNil(connector.origin)
        XCTAssertFalse(connector.invalidAnnouncement)
        let exited = await connector.waitForExit()
        XCTAssertTrue(exited)
        connector.onExit = nil
    }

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
}
