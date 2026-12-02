import Foundation
import XCTest
@testable import ManagerKit

final class SharingOwnerLossTests: XCTestCase {
    @MainActor func testReplacementCapabilitiesCannotBypassDelayedHelperExit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let run = root.appendingPathComponent("private")
        try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let helper = root.appendingPathComponent("fake-helper")
        try """
        #!/bin/bash
        trap 'sleep .5; exit' TERM
        printf '%s\\n' '{"message":"| https://first.trycloudflare.com |"}'
        while true; do sleep .05; done
        """.write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let owned = try CloudflaredConnector(helper: helper, directory: run,
            ingress: XCTUnwrap(URL(string: "https://127.0.0.1:1234")), ca: root.appendingPathComponent("ca.pem"))
        for _ in 0..<50 {
            if owned.origin != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNotNil(owned.origin)
        let manager = Manager(settingsURL: root.appendingPathComponent("settings.json"))
        manager.settings.dataPath = root.path
        manager.experimentalPolicy.setEnabled(true)
        let session = manager.sharingSession
        session.attach(owned)
        session.ownerLost()
        manager.publicSharingIPC.update(status: [
            "ready": true, "lifecycle": "open", "sharingBridge": ["protocol": 2, "priorityStop": true],
            "sharing": ["protocol": 2, "priorityStop": true, "ingress": "loopback-tls",
                        "proof": "manager-https-v2", "instance": "replacement", "modes": ["instant", "stable"]]
        ])
        session.updateReadiness()
        XCTAssertTrue(owned.isRunning)
        XCTAssertFalse(session.canStart)
        await session.select(.stable)
        XCTAssertEqual(session.mode, .instant)
        for _ in 0..<50 {
            if session.canStart { break }
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertFalse(owned.isRunning)
        XCTAssertTrue(session.canStart)
    }
}
