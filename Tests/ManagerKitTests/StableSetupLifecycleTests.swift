import CryptoKit
import Foundation
import XCTest
@testable import ManagerKit

private final class StableProofURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host?.hasSuffix(".example.com") == true
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let origin = "https://" + url.host!
        let scenario = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value
        if scenario == "exit" || scenario == "stop" { return }
        let body: String
        switch url.path {
        case "/.well-known/oauth-authorization-server": body = "{\"issuer\":\"\(origin)\"}"
        case "/.well-known/oauth-protected-resource/mcp":
            body = "{\"resource\":\"\(origin)/mcp\",\"authorization_servers\":[\"\(origin)\"]}"
        default: body = (scenario == "success" || scenario == "discovery-unavailable") ? "fixture" : "DO-NOT-LOG response body"
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: scenario == "unavailable" ? 503 : (scenario?.hasPrefix("core-") == true ? 404 : 200),
            httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class UnavailableDiscoveryURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 503,
            httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("DO-NOT-LOG discovery body".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class StableSetupLifecycleTests: XCTestCase {
    @MainActor func testDomainConfirmationLeavesIngressOffAndExplicitStartActivates() async throws {
        try await exerciseStart(firstResponse: "success")
    }

    @MainActor func testWrongResponseKeepsOffAndRetryReusesReservation() async throws {
        try await exerciseStart(firstResponse: "mismatch")
    }

    @MainActor func testHTTPFailureIsDistinctFromWrongProof() async throws {
        try await exerciseStart(firstResponse: "unavailable")
    }

    @MainActor func testDiscoveryFailureRevokesCommitAndLogsDiscoveryPhase() async throws {
        try await exerciseStart(firstResponse: "discovery-unavailable")
    }

    @MainActor func testUnexpectedHelperExitDuringStartLogsOnce() async throws {
        try await exerciseStart(firstResponse: "exit")
    }

    @MainActor func testUserStopDuringStartDoesNotLogFailure() async throws {
        try await exerciseStart(firstResponse: "stop")
    }

    @MainActor func testCoreSeenAndUnseenRemainOffForHTTP404() async throws {
        try await exerciseStart(firstResponse: "core-seen")
        try await exerciseStart(firstResponse: "core-unseen")
        try await exerciseStart(firstResponse: "core-legacy")
        try await exerciseStart(firstResponse: "core-race")
        try await exerciseStart(firstResponse: "core-expiry")
    }

    @MainActor private func exerciseStart(firstResponse: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let helper = root.appendingPathComponent("helper")
        try "#!/bin/bash\nwhile [ ! -f \"$0.exit\" ]; do sleep .05; done\nexit 1\n".write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        var manager = Manager(settingsURL: root.appendingPathComponent("settings.json"))
        manager.settings.dataPath = root.path
        manager.settings.statePath = root.appendingPathComponent("state").path
        manager.experimentalPolicy.setEnabled(true)
        var session = manager.sharingSession
        let modeKey = "public-sharing:" + root.appendingPathComponent(".public-sharing").path + ":mode"
        defer { UserDefaults.standard.removeObject(forKey: modeKey) }
        let certificate = Data("fixture certificate".utf8)
        let fingerprint = SHA256.hash(data: certificate).map { String(format: "%02X", $0) }.joined(separator: ":")
        final class TokenBox: @unchecked Sendable { var value: String? }
        let savedToken = TokenBox()
        var calls: [String] = []
        var scenario = firstResponse
        func configure(_ manager: Manager) {
            let session = manager.sharingSession
            manager.publicSharingIPC.update(status: [
                "ready": true, "lifecycle": "open", "sharingBridge": ["protocol": 2, "priorityStop": true],
                "sharing": ["protocol": 2, "priorityStop": true, "ingress": "loopback-tls",
                            "proof": "manager-https-v2", "instance": "fixture", "modes": ["instant", "stable"]]
            ])
            session.updateReadiness()
            session.loadIdentity = { _, _ in
                SharingIdentity(certificate: "-----BEGIN CERTIFICATE-----\n" + certificate.base64EncodedString() +
                                "\n-----END CERTIFICATE-----", privateKey: "fixture")
            }
            session.saveConnector = { value, _ in savedToken.value = value }
            session.readConnector = { _ in savedToken.value }
            session.installHelper = { _ in helper }
            manager.sharingProof = { origin, probe, expected, expiry in
                let configuration = URLSessionConfiguration.ephemeral
                configuration.protocolClasses = [StableProofURLProtocol.self]
                try await PublicSharingProof.verify(origin: origin, probe: probe, expected: expected,
                                                    expiresAt: expiry, configuration: configuration)
            }
            manager.sharingDiscovery = { origin in
                let configuration = URLSessionConfiguration.ephemeral
                configuration.protocolClasses = scenario == "discovery-unavailable"
                    ? [UnavailableDiscoveryURLProtocol.self] : [StableProofURLProtocol.self]
                try await PublicSharingProof.verifyDiscovery(origin: origin, configuration: configuration)
            }
            manager.sharingPublication = { _, _ in }
            manager.accountCommandWriter = { [weak manager] command in
                guard let payload = command["payload"] as? [String: Any],
                      let id = command["requestId"] as? String,
                      let operation = payload["operation"] as? String else { return false }
                calls.append(operation)
                var result: [String: Any] = ["event": "sharing-result", "requestId": id]
                switch operation {
                case "prepare":
                    result["generation"] = "stable-fixture"
                    result["ingressUrl"] = "https://127.0.0.1:1234"
                    result["fingerprint256"] = fingerprint
                case "stage":
                    result["generation"] = "stable-fixture"
                    result["probeUrl"] = session.reservation!.origin + "/.well-known/switchboard-ingress-proof?challenge=" + scenario
                    result["expectedResponse"] = "fixture"
                    result["expiresAt"] = Date().addingTimeInterval(scenario == "exit" || scenario == "stop" ? 30 : 2.8).timeIntervalSince1970 * 1000
                case "commit":
                    guard let base = session.reservation?.origin else { return false }
                    result["state"] = "online"
                    result["mode"] = "stable"
                    result["generation"] = "stable-fixture"
                    result["urls"] = ["web": base + "/", "api": base + "/api", "mcp": base + "/mcp"]
                case "revoke":
                    result["state"] = "off"
                    if ["core-seen", "core-race", "core-expiry"].contains(scenario) { result["proofRequestSeen"] = true }
                    if scenario == "core-unseen" { result["proofRequestSeen"] = false }
                case "stop": result["state"] = "off"
                default: return false
                }
                guard let encoded = try? JSONSerialization.data(withJSONObject: result) else { return false }
                if operation == "revoke" && scenario == "core-expiry" {
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(2))
                        manager?.receive(encoded + Data([10]))
                    }
                } else {
                    manager?.receive(encoded + Data([10]))
                    if operation == "revoke" && scenario == "core-race" {
                        // Reset transport after reply receipt, before its waiter resumes.
                        manager?.publicSharingIPC.invalidate()
                        manager?.publicSharingIPC.update(status: [
                            "ready": true, "lifecycle": "open", "sharingBridge": ["protocol": 2, "priorityStop": true],
                            "sharing": ["protocol": 2, "priorityStop": true, "ingress": "loopback-tls",
                                        "proof": "manager-https-v2", "instance": "fixture", "modes": ["instant", "stable"]]
                        ])
                    }
                }
                return true
            }
        }
        configure(manager)
        await session.select(.stable)
        defer { manager.accountCommandWriter = nil }
        let zone = CloudflareProvider.Zone(account: String(repeating: "a", count: 32),
            id: String(repeating: "b", count: 32), domain: "example.com")
        let provider = CloudflareProvider(token: "fixture") { request in
            let url = try XCTUnwrap(request.url)
            let result: Any
            switch (request.httpMethod, url.lastPathComponent) {
            case ("GET", "cfd_tunnel"), ("GET", "dns_records"): result = [] as [String]
            case ("POST", "cfd_tunnel"):
                let body = try XCTUnwrap(request.httpBody)
                let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: String])
                result = ["id": "2779999d-22fd-4810-812c-2e0195528095", "name": try XCTUnwrap(payload["name"])]
            case ("PUT", "configurations"): result = ["version": 1]
            case ("GET", "token"): result = "connector-fixture"
            case ("POST", "dns_records"):
                result = ["id": String(repeating: "c", count: 32), "name": "fixture", "type": "CNAME", "content": "fixture"]
            default: throw URLError(.badURL)
            }
            return (try JSONSerialization.data(withJSONObject: ["success": true, "result": result]),
                    try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
        }
        session.provision(zone, provider: provider)
        for _ in 0..<100 {
            if !session.busy { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(calls, ["prepare", "stop"])
        XCTAssertEqual(session.status, "Ready to start")
        XCTAssertNil(session.urls)
        XCTAssertTrue(session.canStart)

        let reservation = try XCTUnwrap(session.reservation)
        let reservationFile = root.appendingPathComponent(".public-sharing/stable.json")
        let savedReservation = try Data(contentsOf: reservationFile)
        func startAndWait() async throws {
            session.start()
            XCTAssertNil(session.urls)
            for _ in 0..<400 {
                if !session.busy { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertFalse(session.busy)
        }
        let logFile = URL(fileURLWithPath: manager.settings.statePath).appendingPathComponent("manager.log")
        if firstResponse == "exit" || firstResponse == "stop" {
            session.start()
            for _ in 0..<200 {
                if calls.contains("stage") { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(calls.contains("stage"))
            // Let the proof request enter its cancellable transport wait.
            try await Task.sleep(for: .milliseconds(100))
            if firstResponse == "exit" {
                try Data().write(to: URL(fileURLWithPath: helper.path + ".exit"))
            } else {
                let stopped = await session.stop()
                XCTAssertTrue(stopped)
            }
            for _ in 0..<200 {
                if !session.busy { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertFalse(session.busy)
            XCTAssertEqual(session.status, "Off")
            XCTAssertNil(session.urls)
            XCTAssertFalse(calls.contains("commit"))
            let log = (try? String(contentsOf: logFile, encoding: .utf8)) ?? ""
            let failures = log.split(separator: "\n").filter { $0.contains("stable-sharing-failed") }
            XCTAssertEqual(failures.count, firstResponse == "exit" ? 1 : 0)
            if firstResponse == "exit" {
                XCTAssertTrue(log.contains("phase=proof reason=connector-exited"))
            } else {
                XCTAssertNil(session.failure)
            }
            XCTAssertEqual(try Data(contentsOf: reservationFile), savedReservation)
            return
        }
        try await startAndWait()
        if firstResponse != "success" {
            XCTAssertEqual(session.status, "Off")
            XCTAssertNil(session.urls)
            XCTAssertNotNil(session.failure)
            if firstResponse == "discovery-unavailable" {
                XCTAssertTrue(calls.contains("commit"))
                XCTAssertEqual(Array(calls.suffix(3)), ["commit", "revoke", "stop"])
            } else {
                XCTAssertFalse(calls.contains("commit"))
            }
            XCTAssertEqual(session.reservation, reservation)
            XCTAssertEqual(try Data(contentsOf: reservationFile), savedReservation)
            let log = try String(contentsOf: URL(fileURLWithPath: manager.settings.statePath).appendingPathComponent("manager.log"), encoding: .utf8)
            let expectedPhase = firstResponse == "discovery-unavailable" ? "discovery" : "proof"
            let expectedReason = firstResponse == "mismatch" ? "proof-mismatch-or-expired" :
                (firstResponse.hasPrefix("core-") ? "http-404" : "http-503")
            let seen = firstResponse == "core-seen" ? "seen" : (firstResponse == "core-unseen" ? "unseen" : "unknown")
            XCTAssertTrue(log.contains("core-proof=\(seen)"))
            XCTAssertTrue(log.contains("phase=\(expectedPhase) reason=\(expectedReason)"))
            XCTAssertEqual(log.split(separator: "\n").filter { $0.contains("stable-sharing-failed") }.count, 1)
            for secret in ["DO-NOT-LOG", reservation.origin, root.path, "connector-fixture"] {
                XCTAssertFalse(log.contains(secret))
            }
            XCTAssertTrue(session.canStart)
            scenario = "success"
            try await startAndWait()
        }
        XCTAssertEqual(session.status, "Online")
        XCTAssertNotNil(session.urls)
        let stopped = await session.stop()
        XCTAssertTrue(stopped)
        XCTAssertEqual(session.status, "Off")
        XCTAssertNil(session.urls)
        try await startAndWait()
        XCTAssertEqual(session.status, "Online")
        XCTAssertEqual(session.urls?.web, reservation.origin + "/")
        XCTAssertEqual(session.reservation, reservation)
        XCTAssertEqual(try Data(contentsOf: reservationFile), savedReservation)
        let originalStop = await session.stop()
        XCTAssertTrue(originalStop)
        try manager.experimentalPolicy.cleanExit()
        manager.accountCommandWriter = nil
        let settingsURL = manager.settingsURL
        manager = Manager(settingsURL: settingsURL)
        manager.settings.dataPath = root.path
        manager.settings.statePath = root.appendingPathComponent("state").path
        manager.experimentalPolicy.setEnabled(true)
        session = manager.sharingSession
        configure(manager)
        await session.select(.stable)
        XCTAssertEqual(session.reservation, reservation)
        XCTAssertEqual(savedToken.value, "connector-fixture")
        calls.removeAll()
        try await startAndWait()
        XCTAssertEqual(calls, ["prepare", "stage", "commit"])
        XCTAssertEqual(session.status, "Online")
        XCTAssertEqual(session.urls?.web, reservation.origin + "/")
        XCTAssertEqual(try Data(contentsOf: reservationFile), savedReservation)
        let finalStop = await session.stop()
        XCTAssertTrue(finalStop)
    }
}
