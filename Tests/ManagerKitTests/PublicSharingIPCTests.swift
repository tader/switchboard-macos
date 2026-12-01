import Foundation
import XCTest
@testable import ManagerKit

final class PublicSharingIPCTests: XCTestCase {
    private static var current: [String: Any] { [
        "protocol": 2, "priorityStop": true, "ingress": "loopback-tls",
        "proof": "manager-https-v2", "instance": "fixture-instance", "modes": ["instant", "stable"]
    ] }
    private static var bridge: [String: Any] { ["protocol": 2, "priorityStop": true] }

    @MainActor private func status(_ core: [String: Any] = current, _ bridge: [String: Any] = bridge) -> [String: Any] {
        ["event": "status", "ready": true, "lifecycle": "open", "attention": 0,
         "sharing": core, "sharingBridge": bridge]
    }

    @MainActor func testMixedVersionsAndMalformedFlagsFailClosed() throws {
        for fixture in [
            status(), status([:]), status(Self.current, [:]),
            status(Self.current, ["protocol": 1, "priorityStop": true]),
            status(Self.current, ["protocol": 2, "priorityStop": 1]),
            status(Self.current, ["protocol": "2", "priorityStop": true])
        ].enumerated() {
            let bytes = try JSONSerialization.data(withJSONObject: fixture.element)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            let capability = PublicSharingCapability(status: json)
            if fixture.offset == 0 { XCTAssertEqual(capability?.modes, [.instant, .stable]) }
            else { XCTAssertNil(capability) }
        }
    }

    @MainActor func testNativeStatusPreservesLocalReadinessWhenSharingIsUnavailable() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let manager = Manager(settingsURL: root.appendingPathComponent("settings.json"))
        manager.phase = "Running"
        manager.receive(try JSONSerialization.data(withJSONObject: status()) + Data([10]))
        XCTAssertEqual(manager.publicSharingIPC.capability?.instance, "fixture-instance")
        XCTAssertTrue(manager.canOpenBrowser)

        let superseded = status(Self.current, ["protocol": 1, "priorityStop": true])
        manager.receive(try JSONSerialization.data(withJSONObject: superseded) + Data([10]))
        XCTAssertNil(manager.publicSharingIPC.capability)
        XCTAssertTrue(manager.canOpenBrowser)
        do {
            _ = try await manager.sharingCommand("prepare", mode: .instant)
            XCTFail("An unsupported bridge accepted an Instant prepare")
        } catch {
            XCTAssertEqual(error as? PublicSharingIPCError, .unavailable)
        }
    }

    func testOriginsRequireExactHTTPSAuthorities() throws {
        for origin in [
            "https://x.y.trycloudflare.com", "https://x.trycloudflare.com:443",
            "https://X.trycloudflare.com", "https://x.trycloudflare.com.",
            "https://x.trycloudflare.com/", "https://x.trycloudflare.com?challenge=x",
            "https://user@x.trycloudflare.com", "http://x.trycloudflare.com"
        ] {
            XCTAssertThrowsError(try PublicSharingProof.origin(origin, mode: .instant))
        }
        XCTAssertEqual(try PublicSharingProof.origin("https://x-9.trycloudflare.com", mode: .instant).host,
                       "x-9.trycloudflare.com")
        XCTAssertEqual(try PublicSharingProof.origin("https://switchboard.example.com", mode: .stable).host,
                       "switchboard.example.com")
    }

    @MainActor func testStopFencesDelayedResultsAndPreservesCorrelation() async throws {
        let ipc = PublicSharingIPC()
        ipc.update(status: status())
        let prepared = expectation(description: "prepare written")
        let stable = Task {
            try await ipc.send(operation: "prepare", mode: .stable) { _ in
                prepared.fulfill()
                return true
            }
        }
        let waitResult = await XCTWaiter.fulfillment(of: [prepared], timeout: 1)
        XCTAssertEqual(waitResult, .completed)
        let result = try await ipc.send(operation: "stop") { command in
            let payload = command["payload"] as? [String: Any]
            XCTAssertEqual(payload?["instance"] as? String, "fixture-instance")
            XCTAssertEqual(payload?["operation"] as? String, "stop")
            ipc.receive(["requestId": "unrelated", "state": "online"])
            ipc.receive(["requestId": command["requestId"] as? String ?? "", "state": "off"])
            return true
        }
        XCTAssertEqual(result.state, "off")
        switch await stable.result {
        case .failure(let error): XCTAssertEqual(error as? PublicSharingIPCError, .interrupted)
        case .success: XCTFail("Stop did not interrupt preparation")
        }
    }
}
