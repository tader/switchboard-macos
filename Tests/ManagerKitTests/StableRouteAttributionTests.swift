import Foundation
import XCTest
@testable import ManagerKit

private final class SplitEventProofURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "stable.example.com" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 404,
            httpVersion: "HTTP/1.1", headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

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

    func testNoncanonicalHostnameCannotBeSkipped() throws {
        let fallback = ["service": "http_status:404"]
        for hostname in ["STABLE.EXAMPLE.COM", "stablé.example.com", "xn--stabl-fsa.example.com",
                         "stable.example.com.", "stable..example.com"] {
            var earlier = rule; earlier["hostname"] = hostname
            earlier["service"] = "https://127.0.0.1:4321"
            XCTAssertEqual(expected.compare(try config([earlier, rule, fallback])), .unknown)
            XCTAssertEqual(expected.compare(try config([earlier, fallback])), .unknown)
            // A canonical exact rule selected first needs no later comparison.
            XCTAssertEqual(expected.compare(try config([rule, earlier, fallback])), .match)
        }
    }

    @MainActor func testPartialAndQueuedEventCannotCreditPreviousMatchAcrossProof() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let run = root.appendingPathComponent("run")
        try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func event(_ rule: [String: Any], version: Int) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: ["message": "Updated to new configuration",
                "config": config([rule, ["service": "http_status:404"]]), "version": version]), as: UTF8.self)
        }
        let initial = try event(rule, version: 1)
        var changed = rule; changed["service"] = "https://127.0.0.1:4321"
        let replacement = try event(changed, version: 2)
        let split = replacement.index(replacement.startIndex, offsetBy: replacement.count / 2)
        let helper = root.appendingPathComponent("fixture-helper")
        try """
        #!/bin/bash
        cat <<'EVENTS'
        \(initial)
        EVENTS
        while [ ! -f begin ]; do sleep .01; done
        printf '%s' '\(replacement[..<split])'
        touch partial
        while [ ! -f finish ]; do sleep .01; done
        cat <<'EVENTS'
        \(replacement[split...])
        EVENTS
        while true; do sleep .05; done
        """.write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let connector = try CloudflaredConnector(helper: helper, directory: run,
            ingress: URL(string: expected.service)!, ca: URL(fileURLWithPath: expected.caPath),
            token: "fixture-token", expectedOrigin: URL(string: "https://" + expected.host)!)
        for _ in 0..<100 {
            if connector.appliedRoute.result == .match { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(connector.appliedRoute.result, .match)
        try Data().write(to: run.appendingPathComponent("begin"))
        // Keep the main actor occupied while pipe bytes queue for consumption.
        for _ in 0..<100 {
            if FileManager.default.fileExists(atPath: run.appendingPathComponent("partial").path) { break }
            usleep(10_000)
        }
        usleep(100_000)
        let dispatch = connector.appliedRoute
        XCTAssertEqual(dispatch.result, .unknown)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SplitEventProofURLProtocol.self]
        do {
            try await PublicSharingProof.verify(origin: URL(string: "https://stable.example.com")!,
                probe: "https://stable.example.com/.well-known/switchboard-ingress-proof?challenge=fixture",
                expected: "fixture", expiresAt: Date().addingTimeInterval(5), configuration: configuration)
            XCTFail("Substituted 404 must fail proof")
        } catch PublicSharingProofError.httpStatus(404) {}
        let completion = connector.appliedRoute
        XCTAssertEqual(completion.result, .unknown)
        XCTAssertEqual(dispatch.ending(at: completion), .unknown)
        try Data().write(to: run.appendingPathComponent("finish"))
        for _ in 0..<100 {
            if connector.appliedRoute.result == .mismatch { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(connector.appliedRoute.result, .mismatch)
        let exited = await connector.waitForExit()
        XCTAssertTrue(exited)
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
        XCTAssertGreaterThan(connector.appliedRoute.serial, 0)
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
