import CryptoKit
import Foundation
import XCTest
@testable import ManagerKit

final class StableSetupLifecycleTests: XCTestCase {
    @MainActor func testDomainConfirmationLeavesIngressOffAndExplicitStartActivates() async throws {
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
        let savedManagement = TokenBox()
        session.saveManagement = { value, _ in savedManagement.value = value }
        session.readManagement = { _ in savedManagement.value }
        session.installHelper = { _ in helper }
        manager.sharingProof = { _, _, _, _ in }
        manager.sharingDiscovery = { _ in }
        manager.sharingPublication = { _, _ in }

        var calls: [String] = []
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
                result["probeUrl"] = "https://example.com/proof"
                result["expectedResponse"] = "fixture"
                result["expiresAt"] = Date().addingTimeInterval(30).timeIntervalSince1970 * 1000
            case "commit":
                guard let base = session.reservation?.origin else { return false }
                result["state"] = "online"
                result["mode"] = "stable"
                result["generation"] = "stable-fixture"
                result["urls"] = ["web": base + "/", "api": base + "/api", "mcp": base + "/mcp"]
            case "stop": result["state"] = "off"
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
                let body = try XCTUnwrap(request.httpBody)
                var record = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
                record["id"] = String(repeating: "c", count: 32)
                result = record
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
        XCTAssertEqual(savedManagement.value, "fixture")
        XCTAssertEqual(savedToken.value, "connector-fixture")

        session.start()
        for _ in 0..<100 {
            if !session.busy { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(calls, ["prepare", "stop", "prepare", "stage", "commit"])
        XCTAssertEqual(session.status, "Online")
        XCTAssertNotNil(session.urls)
        let activeAddress = try XCTUnwrap(session.urls?.web)
        let reservation = try XCTUnwrap(session.reservation)
        let cloudflare = SettingsCloudflareFixture(old: reservation, oldZone: zone, destination: zone,
            caPath: root.appendingPathComponent(".public-sharing/origin-ca.pem").path)
        let replacement = CloudflareProvider(token: "rotated-management-token") { try await cloudflare.handle($0) }
        session.removeCredential = { _ in }
        try await session.saveStableSettings(zone, provider: replacement, expected: reservation, epoch: session.consentEpoch)
        XCTAssertEqual(session.urls?.web, activeAddress)
        XCTAssertEqual(session.status, "Online")
        XCTAssertEqual(calls, ["prepare", "stop", "prepare", "stage", "commit"])
        XCTAssertEqual(savedToken.value, "connector-fixture")
        XCTAssertEqual(savedManagement.value, "rotated-management-token")
        let stopped = await session.stop()
        XCTAssertTrue(stopped)
    }
}
