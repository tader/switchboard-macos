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
        let body: String
        switch url.path {
        case "/.well-known/oauth-authorization-server": body = "{\"issuer\":\"\(origin)\"}"
        case "/.well-known/oauth-protected-resource/mcp":
            body = "{\"resource\":\"\(origin)/mcp\",\"authorization_servers\":[\"\(origin)\"]}"
        default: body = scenario == "success" ? "fixture" : "DO-NOT-LOG response body"
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: scenario == "unavailable" ? 503 : 200,
            httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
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

    @MainActor private func exerciseStart(firstResponse: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let helper = root.appendingPathComponent("helper")
        try "#!/bin/bash\nwhile true; do sleep .05; done\n".write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let manager = Manager(settingsURL: root.appendingPathComponent("settings.json"))
        manager.settings.dataPath = root.path
        manager.settings.statePath = root.appendingPathComponent("state").path
        manager.experimentalPolicy.setEnabled(true)
        let session = manager.sharingSession
        let modeKey = "public-sharing:" + root.appendingPathComponent(".public-sharing").path + ":mode"
        defer { UserDefaults.standard.removeObject(forKey: modeKey) }
        manager.publicSharingIPC.update(status: [
            "ready": true, "lifecycle": "open", "sharingBridge": ["protocol": 2, "priorityStop": true],
            "sharing": ["protocol": 2, "priorityStop": true, "ingress": "loopback-tls",
                        "proof": "manager-https-v2", "instance": "fixture", "modes": ["instant", "stable"]]
        ])
        session.updateReadiness()
        await session.select(.stable)
        let certificate = Data("fixture certificate".utf8)
        session.loadIdentity = { _, _ in
            SharingIdentity(certificate: "-----BEGIN CERTIFICATE-----\n" + certificate.base64EncodedString() +
                            "\n-----END CERTIFICATE-----", privateKey: "fixture")
        }
        let fingerprint = SHA256.hash(data: certificate).map { String(format: "%02X", $0) }.joined(separator: ":")
        final class TokenBox: @unchecked Sendable { var value: String? }
        let savedToken = TokenBox()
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
            configuration.protocolClasses = [StableProofURLProtocol.self]
            try await PublicSharingProof.verifyDiscovery(origin: origin, configuration: configuration)
        }
        manager.sharingPublication = { _, _ in }

        var calls: [String] = []
        var scenario = firstResponse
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
                result["expiresAt"] = Date().addingTimeInterval(2.8).timeIntervalSince1970 * 1000
            case "commit":
                guard let base = session.reservation?.origin else { return false }
                result["state"] = "online"
                result["mode"] = "stable"
                result["generation"] = "stable-fixture"
                result["urls"] = ["web": base + "/", "api": base + "/api", "mcp": base + "/mcp"]
            case "stop", "revoke": result["state"] = "off"
            default: return false
            }
            guard let encoded = try? JSONSerialization.data(withJSONObject: result) else { return false }
            manager?.receive(encoded + Data([10]))
            return true
        }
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
        try await startAndWait()
        if firstResponse != "success" {
            XCTAssertEqual(session.status, "Off")
            XCTAssertNil(session.urls)
            XCTAssertNotNil(session.failure)
            XCTAssertFalse(calls.contains("commit"))
            XCTAssertEqual(session.reservation, reservation)
            XCTAssertEqual(try Data(contentsOf: reservationFile), savedReservation)
            let log = try String(contentsOf: URL(fileURLWithPath: manager.settings.statePath).appendingPathComponent("manager.log"), encoding: .utf8)
            XCTAssertTrue(log.contains(firstResponse == "unavailable" ? "reason=http-503" : "reason=proof-mismatch-or-expired"))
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
        // Reload the persisted reservation as a fresh session would on app launch.
        let reloaded = SharingSession(manager: manager)
        reloaded.updateReadiness()
        XCTAssertEqual(reloaded.reservation, reservation)
        XCTAssertEqual(savedToken.value, "connector-fixture")
        let finalStop = await session.stop()
        XCTAssertTrue(finalStop)
    }
}
