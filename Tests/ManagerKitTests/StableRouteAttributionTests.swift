import Foundation
import XCTest
@testable import ManagerKit

final class StableRouteAttributionTests: XCTestCase {
    let expected = StableRouteExpectation(host: "stable.example.com", service: "https://127.0.0.1:1234", caPath: "/fixture/ca.pem")
    var rule: [String: Any] {
        ["hostname": "stable.example.com", "service": "https://127.0.0.1:1234",
         "originRequest": ["originServerName": SharingIdentity.serverName, "caPool": "/fixture/ca.pem"]]
    }
    func config(_ rules: [[String: Any]], global: [String: Any] = [:]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: ["ingress": rules, "originRequest": global]), as: UTF8.self)
    }

    func testOrderedSelectionAndConservativeUnknowns() throws {
        let fallback = ["service": "http_status:404"]
        XCTAssertEqual(expected.compare(try config([rule, fallback])), .match)
        XCTAssertEqual(expected.compare(try config([fallback, rule, fallback])), .mismatch)
        var wrongHost = rule; wrongHost["hostname"] = "stale.example.com"
        XCTAssertEqual(expected.compare(try config([wrongHost, fallback])), .mismatch)
        var wrongPort = rule; wrongPort["service"] = "https://127.0.0.1:4321"
        XCTAssertEqual(expected.compare(try config([wrongPort, fallback])), .mismatch)
        var wildcard = rule; wildcard["hostname"] = "*.example.com"
        XCTAssertEqual(expected.compare(try config([wildcard, rule, fallback])), .unknown)
        var path = rule; path["path"] = "^/other"
        XCTAssertEqual(expected.compare(try config([path, fallback])), .unknown)
        var missing = rule; missing.removeValue(forKey: "originRequest")
        XCTAssertEqual(expected.compare(try config([missing, fallback])), .unknown)
        XCTAssertEqual(expected.compare(String(repeating: "secret-sentinel", count: 5000)), .unknown)
        XCTAssertEqual(expected.compare("invalid private configuration"), .unknown)
    }

    func testEffectiveOriginOptionsAndLateApplicationCannotBeCredited() throws {
        let fallback = ["service": "http_status:404"]
        XCTAssertEqual(expected.compare(try config([rule, fallback], global: ["httpHostHeader": "wrong.example.com"])), .mismatch)
        XCTAssertEqual(expected.compare(try config([rule, fallback], global: ["noTLSVerify": true])), .mismatch)
        XCTAssertEqual(expected.compare(try config([rule, fallback], global: ["noTLSVerify": "false"])), .unknown)
        XCTAssertEqual(expected.compare(try config([rule, fallback], global: ["secret-sentinel": "do-not-log"])), .unknown)
        let atDispatch = AppliedRouteSnapshot(serial: 1, result: .match)
        XCTAssertEqual(atDispatch.ending(at: atDispatch), .match)
        XCTAssertEqual(atDispatch.ending(at: AppliedRouteSnapshot(serial: 2, result: .match)), .unknown)
        XCTAssertEqual(atDispatch.ending(at: nil), .unknown)
    }

    @MainActor func testRejectedUpdateRetainsLastSuccessfulConfiguration() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let run = root.appendingPathComponent("run")
        try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let raw = try config([rule, ["service": "http_status:404"]])
        let event = String(decoding: try JSONSerialization.data(withJSONObject:
            ["message": "Updated to new configuration", "config": raw, "version": 1]), as: UTF8.self)
        let helper = root.appendingPathComponent("fixture-helper")
        try """
        #!/bin/bash
        cat <<'EVENTS'
        \(event)
        {"message":"Failed to update ingress","error":"secret-sentinel"}
        EVENTS
        while true; do sleep .05; done
        """.write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let connector = try CloudflaredConnector(helper: helper, directory: run,
            ingress: URL(string: expected.service)!, ca: URL(fileURLWithPath: expected.caPath),
            token: "fixture-token", expectedOrigin: URL(string: "https://" + expected.host)!)
        for _ in 0..<100 {
            if connector.routeStatus == .rejected { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(connector.routeStatus, .rejected)
        XCTAssertEqual(connector.appliedRoute.result, .match)
        XCTAssertEqual(connector.appliedRoute.serial, 1)
        let exited = await connector.waitForExit()
        XCTAssertTrue(exited)
    }
    @MainActor func testOversizedCompleteEventIsUnknownWithoutInvalidatingStableProof() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let run = root.appendingPathComponent("run")
        try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let raw = try config([rule, ["service": "http_status:404"]])
        let event = String(decoding: try JSONSerialization.data(withJSONObject:
            ["message": "Updated to new configuration", "config": raw, "version": 1]), as: UTF8.self)
        let helper = root.appendingPathComponent("fixture-helper")
        let oversized = String(repeating: "secret-sentinel", count: 6000)
        try """
        #!/bin/bash
        cat <<'EVENTS'
        \(event)
        \(oversized)
        {"message":"Registered tunnel connection"}
        EVENTS
        while true; do sleep .05; done
        """.write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let connector = try CloudflaredConnector(helper: helper, directory: run,
            ingress: URL(string: expected.service)!, ca: URL(fileURLWithPath: expected.caPath),
            token: "fixture-token", expectedOrigin: URL(string: "https://" + expected.host)!)
        for _ in 0..<100 {
            if connector.registered { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(connector.registered)
        XCTAssertEqual(connector.appliedRoute.result, .unknown)
        XCTAssertFalse(connector.invalidAnnouncement)
        let exited = await connector.waitForExit()
        XCTAssertTrue(exited)
    }

}
