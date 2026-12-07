import Foundation
import XCTest
@testable import ManagerKit

final class StoppedStableRotationTests: XCTestCase {
    @MainActor func testStoppedRotationReplacesReservationWithoutStartingSharing() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let data = root.appendingPathComponent("data")
        let storage = data.appendingPathComponent(".public-sharing")
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        defer {
            for suffix in [":mode", ":autostart:instant", ":autostart:stable"] {
                UserDefaults.standard.removeObject(forKey: "public-sharing:" + storage.path + suffix)
            }
        }

        let old = CloudflareProvider.Reservation(zone: String(repeating: "a", count: 32),
            account: String(repeating: "b", count: 32), tunnel: "2779999d-22fd-4810-812c-2e0195528095",
            dnsRecord: String(repeating: "c", count: 32), origin: "https://old.example.com",
            ingress: "https://127.0.0.1:1234")
        let saved = storage.appendingPathComponent("stable.json")
        try JSONEncoder().encode(old).write(to: saved)
        let manager = Manager(settingsURL: root.appendingPathComponent("settings.json"))
        manager.settings.dataPath = data.path
        manager.phase = "Running"
        let status = """
        {"event":"status","ready":true,"lifecycle":"open","attention":0,
        "sharingBridge":{"protocol":2,"priorityStop":true},
        "sharing":{"protocol":2,"priorityStop":true,"ingress":"loopback-tls",
        "proof":"manager-https-v2","instance":"fixture","modes":["stable"]}}
        """
        manager.receive(Data(status.split(whereSeparator: \.isNewline).joined().utf8) + Data([10]))
        manager.experimentalPolicy.setEnabled(true)
        let session = manager.sharingSession
        XCTAssertFalse(session.autostart(.instant))
        XCTAssertFalse(session.autostart(.stable))
        session.setAutostart(true, for: .instant)
        XCTAssertFalse(session.autostart(.stable))
        await session.select(.stable)
        XCTAssertTrue(session.canRotateStable)
        let config = TestTunnelConfig(old: old, caPath: storage.appendingPathComponent("origin-ca.pem").path)
        let provider = CloudflareProvider(token: "fixture") { request in
            let url = try XCTUnwrap(request.url)
            let result: Any
            switch (request.httpMethod, url.lastPathComponent) {
            case ("GET", old.zone):
                result = ["account": ["id": old.account], "id": old.zone, "name": "example.com", "status": "active"]
            case ("GET", "configurations"): result = try JSONSerialization.jsonObject(with: Data(await config.read()))
            case ("PUT", "configurations"):
                await config.write(Array(try XCTUnwrap(request.httpBody)))
                result = ["version": 1]
            case ("GET", "dns_records"):
                result = (url.query?.contains("old.example.com") == true)
                    ? [["id": old.dnsRecord, "name": "old.example.com", "type": "CNAME",
                        "content": old.tunnel + ".cfargotunnel.com"]] : []
            case ("POST", "dns_records"):
                let body = try XCTUnwrap(request.httpBody)
                var record = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
                record["id"] = String(repeating: "d", count: 32)
                result = record
            case ("DELETE", old.dnsRecord): result = ["id": old.dnsRecord]
            default: throw URLError(.badURL)
            }
            return (try JSONSerialization.data(withJSONObject: ["success": true, "result": result]),
                    try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
        }
        session.rotateStable(provider: provider)
        for _ in 0..<100 {
            if !session.busy { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(session.busy)
        XCTAssertNil(session.failure)
        XCTAssertNil(session.urls)
        XCTAssertFalse(session.canStop)
        XCTAssertEqual(session.status, "Off")
        let replacement = try JSONDecoder().decode(CloudflareProvider.Reservation.self, from: Data(contentsOf: saved))
        XCTAssertEqual(replacement.tunnel, old.tunnel)
        XCTAssertNotEqual(replacement.origin, old.origin)
        XCTAssertEqual(session.reservation, replacement)
        XCTAssertNil(try StableRotation.load(from: storage))

        let verificationStarted = expectation(description: "Cloudflare request in flight")
        session.rotateStable(provider: CloudflareProvider(token: "fixture") { _ in
            verificationStarted.fulfill()
            try await Task.sleep(for: .seconds(30))
            throw URLError(.timedOut)
        })
        let verificationWait = await XCTWaiter.fulfillment(of: [verificationStarted], timeout: 1)
        XCTAssertEqual(verificationWait, .completed)
        var operations: [String] = []
        manager.accountCommandWriter = { command in
            guard let payload = command["payload"] as? [String: Any],
                  let operation = payload["operation"] as? String,
                  let id = command["requestId"] as? String else { return false }
            operations.append(operation)
            manager.receive(Data("{\"event\":\"sharing-result\",\"requestId\":\"\(id)\",\"state\":\"off\"}\n".utf8))
            return true
        }
        let stopped = await session.stop()
        manager.accountCommandWriter = nil
        XCTAssertTrue(stopped)
        XCTAssertEqual(operations, ["stop"])
        XCTAssertNil(session.urls)
        XCTAssertEqual(session.status, "Off")
        XCTAssertEqual(session.reservation, replacement)
    }
}

private actor TestTunnelConfig {
    var data: [UInt8]

    init(old: CloudflareProvider.Reservation, caPath: String) {
        data = Array((try? JSONSerialization.data(withJSONObject: ["config": ["ingress": [
            ["hostname": URL(string: old.origin)?.host ?? "", "service": old.ingress,
             "originRequest": ["originServerName": SharingIdentity.serverName, "caPool": caPath]],
            ["service": "http_status:404"]
        ]]])) ?? Data())
    }

    func read() -> [UInt8] { data }
    func write(_ data: [UInt8]) { self.data = data }
}
