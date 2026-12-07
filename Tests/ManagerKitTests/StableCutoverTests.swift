import Foundation
import XCTest
@testable import ManagerKit

final class StableCutoverTests: XCTestCase {
    @MainActor func testResetBeforeRevokeSubmissionCannotBorrowReceiptFromNewEpoch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = Manager(settingsURL: root.appendingPathComponent("settings.json"))
        let status: [String: Any] = [
            "ready": true, "lifecycle": "open", "sharingBridge": ["protocol": 2, "priorityStop": true],
            "sharing": ["protocol": 2, "priorityStop": true, "ingress": "loopback-tls",
                "proof": "manager-https-v2", "instance": "same-core", "modes": ["stable"]]
        ]
        manager.publicSharingIPC.update(status: status)
        manager.sharingProof = { _, _, _, _ in throw PublicSharingProofError.invalidChallenge }
        let staged = try JSONDecoder().decode(PublicSharingReply.self, from: JSONSerialization.data(withJSONObject: [
            "generation": "fixture", "probeUrl": "https://stable.example.com/proof",
            "expectedResponse": "fixture", "expiresAt": Date().addingTimeInterval(30).timeIntervalSince1970 * 1000
        ]))
        var currentChecks = 0, reset = false
        var operations: [String] = []
        var observations: [SharingObservation] = []
        manager.accountCommandWriter = { command in
            XCTAssertTrue(reset, "Re-advertisement must precede revoke submission")
            let payload = command["payload"] as! [String: Any]
            operations.append(payload["operation"] as! String)
            let response: [String: Any] = ["event": "sharing-result", "requestId": command["requestId"]!,
                "state": "off", "proofRequestSeen": true]
            manager.receive(try! JSONSerialization.data(withJSONObject: response) + Data([10]))
            return true
        }
        defer { manager.accountCommandWriter = nil }
        do {
            _ = try await manager.verifySharingCandidate(origin: URL(string: "https://stable.example.com")!,
                mode: .stable, generation: "fixture", staged: staged,
                proofObservation: { observations.append($0) }, isCurrent: {
                    currentChecks += 1
                    if currentChecks == 3 {
                        // Queue ahead of the cleanup task, after its outer eligibility check.
                        Task { @MainActor in
                            manager.publicSharingIPC.invalidate()
                            manager.publicSharingIPC.update(status: status)
                            reset = true
                        }
                    }
                    return true
                })
            XCTFail("Failed proof must not commit")
        } catch PublicSharingProofError.invalidChallenge {}
        XCTAssertTrue(reset)
        XCTAssertEqual(operations, ["revoke"])
        XCTAssertTrue(observations.isEmpty, "The diagnostic must retain its default unknown")
    }

    func testIntentSurvivesLostReplyAndOwnerRestart() throws {
        for (instance, state, generation, retainedNew) in [
            ("old-core", "online", "next", true),
            ("old-core", "online", "old", false),
            ("old-core", "off", "", true),
            ("new-core", "off", "", true)
        ] {
            var journal = try restartedJournal()
            let snapshot = try reply(state: state, generation: generation)
            XCTAssertTrue(journal.reconcile(instance: instance, snapshot: snapshot))
            XCTAssertNil(journal.intent)
            XCTAssertEqual(journal.retained.origin, retainedNew ? "https://new.example.com" : "https://old.example.com")
        }
        var unresolved = try restartedJournal()
        XCTAssertFalse(unresolved.reconcile(instance: "old-core", snapshot: nil))
        XCTAssertNotNil(unresolved.intent)
    }

    @MainActor func testDiscoveryFailureKeepsAcknowledgedReplacementAfterRestart() async throws {
        var journal = try restartedJournal()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let manager = Manager(settingsURL: root.appendingPathComponent("settings.json"))
        manager.publicSharingIPC.update(status: [
            "ready": true, "lifecycle": "open", "sharingBridge": ["protocol": 2, "priorityStop": true],
            "sharing": ["protocol": 2, "priorityStop": true, "ingress": "loopback-tls",
                        "proof": "manager-https-v2", "instance": "old-core", "modes": ["stable"]]
        ])
        manager.experimentalPolicy.setEnabled(true)
        manager.sharingProof = { _, _, _, _ in }
        manager.sharingDiscovery = { _ in throw PublicSharingProofError.discoveryMismatch }
        manager.sharingPublication = { _, _ in }
        var operations: [String] = []
        manager.accountCommandWriter = { [weak manager] command in
            guard let request = command["requestId"] as? String,
                  let payload = command["payload"] as? [String: Any],
                  let operation = payload["operation"] as? String else { return false }
            operations.append(operation)
            guard let bytes = try? JSONSerialization.data(withJSONObject: [
                "event": "sharing-result", "requestId": request, "state": "online",
                "mode": "stable", "generation": "next",
                "urls": ["web": "https://new.example.com/", "api": "https://new.example.com/api",
                         "mcp": "https://new.example.com/mcp"]
            ]) else { return false }
            manager?.receive(bytes + Data([10]))
            return true
        }
        let staged = try JSONDecoder().decode(PublicSharingReply.self, from: JSONSerialization.data(withJSONObject: [
            "generation": "next", "probeUrl": "https://new.example.com/proof",
            "expectedResponse": "fixture", "expiresAt": Date().addingTimeInterval(30).timeIntervalSince1970 * 1000
        ]))
        let origin = try XCTUnwrap(URL(string: "https://new.example.com"))
        do {
            _ = try await manager.verifySharingCandidate(
                origin: origin, mode: .stable, generation: "next", staged: staged,
                revokeOnFailure: false, didCommit: {
                    journal.committed = true
                    journal.intent = nil
                }, isCurrent: { true })
            XCTFail("Discovery failure published URLs")
        } catch PublicSharingProofError.discoveryMismatch {}
        XCTAssertEqual(operations, ["commit"])
        let restored = try JSONDecoder().decode(StableRotation.self, from: JSONEncoder().encode(journal))
        XCTAssertEqual(restored.retained.origin, "https://new.example.com")
        XCTAssertEqual(restored.retired.origin, "https://old.example.com")
    }

    private func restartedJournal() throws -> StableRotation {
        func route(_ hostname: String) -> CloudflareProvider.Reservation {
            .init(zone: "", account: "", tunnel: "", dnsRecord: "", origin: "https://" + hostname + ".example.com", ingress: "")
        }
        let journal = StableRotation(old: route("old"), replacement: route("new"),
                                     intent: .init(instance: "old-core", previous: "old", candidate: "next"))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try journal.save(in: directory)
        return try XCTUnwrap(StableRotation.load(from: directory))
    }

    private func reply(state: String, generation: String) throws -> PublicSharingReply {
        try JSONDecoder().decode(PublicSharingReply.self, from: JSONEncoder().encode(["state": state, "generation": generation]))
    }
}
