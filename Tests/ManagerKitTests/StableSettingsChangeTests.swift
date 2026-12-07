import Foundation
import XCTest
@testable import ManagerKit

final class StableSettingsChangeTests: XCTestCase {
    @MainActor func testRotationPreservesReservationAndRecoversLostTXTResponses() async throws {
        let fixture = try SettingsFixture()
        defer { fixture.close() }
        let session = fixture.manager.sharingSession
        try await session.saveStableSettings(fixture.zone, provider: fixture.provider("lost-replies"),
                                             expected: fixture.old, epoch: session.consentEpoch)
        let saved = try XCTUnwrap(session.reservation)
        XCTAssertEqual(saved.origin, fixture.old.origin)
        XCTAssertEqual(saved.tunnel, fixture.old.tunnel)
        XCTAssertEqual(saved.connectorScoped, fixture.old.connectorScoped)
        let token = try await session.managementToken(for: saved)
        XCTAssertEqual(token, "lost-replies")
        XCTAssertNil(session.settingsChange)
        let records = await fixture.cloudflare.temporaryRecords
        XCTAssertTrue(records.isEmpty)
        XCTAssertTrue(fixture.commands.isEmpty)
    }

    @MainActor func testReadOnlyDNSAndLockedKeychainKeepPreviousCredentialAndAllowRetry() async throws {
        let fixture = try SettingsFixture()
        defer { fixture.close() }
        let session = fixture.manager.sharingSession
        for rejected in ["read-only", "locked-keychain"] {
            do {
                try await session.saveStableSettings(fixture.zone, provider: fixture.provider(rejected),
                                                     expected: fixture.old, epoch: session.consentEpoch)
                XCTFail("Expected failure for \(rejected)")
            } catch {
                XCTAssertEqual(session.reservation, fixture.old)
                let token = try await session.managementToken(for: fixture.old)
                XCTAssertEqual(token, "previous")
            }
        }
        try await session.cleanupStableSettings(provider: nil, expected: fixture.old)
        try await session.saveStableSettings(fixture.zone, provider: fixture.provider("replacement"),
                                             expected: fixture.old, epoch: session.consentEpoch)
        let saved = try XCTUnwrap(session.reservation)
        let token = try await session.managementToken(for: saved)
        XCTAssertEqual(token, "replacement")
        let records = await fixture.cloudflare.temporaryRecords
        XCTAssertTrue(records.isEmpty)
    }

    @MainActor func testReplacementStopsBeforeProvisioningWhenIngressIsUncertain() async throws {
        let fixture = try SettingsFixture()
        defer { fixture.close() }
        fixture.coreState = "suspended"
        let session = fixture.manager.sharingSession
        do {
            try await session.saveStableSettings(fixture.destination, provider: fixture.provider("destination"),
                                                 expected: fixture.old, epoch: session.consentEpoch)
            XCTFail("Replacement needs verified shutdown")
        } catch {
            XCTAssertEqual(session.reservation, fixture.old)
            XCTAssertNil(session.settingsChange)
        }
        let creates = await fixture.cloudflare.tunnelCreates
        XCTAssertEqual(creates, 0)
    }

    @MainActor func testReplacementSurvivesFailedReservationWriteAndRelaunchDoesNotAutostart() async throws {
        let fixture = try SettingsFixture()
        defer { fixture.close() }
        let session = fixture.manager.sharingSession
        let file = fixture.storage.appendingPathComponent("stable.json")
        let prior = fixture.storage.appendingPathComponent("prior.json")
        try FileManager.default.moveItem(at: file, to: prior)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        try Data().write(to: file.appendingPathComponent("block-file-replacement"))
        do {
            try await session.saveStableSettings(fixture.destination, provider: fixture.provider("both-zones"),
                                                 expected: fixture.old, epoch: session.consentEpoch)
            XCTFail("Expected the atomic reservation write to fail")
        } catch {
            XCTAssertEqual(session.reservation, fixture.old)
            XCTAssertNil(session.cleanupOwner)
        }
        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: prior, to: file)
        try await session.saveStableSettings(fixture.destination, provider: fixture.provider("both-zones"),
                                             expected: fixture.old, epoch: session.consentEpoch)
        let saved = try XCTUnwrap(session.reservation)
        let candidates = await fixture.cloudflare.tunnelCreates
        XCTAssertEqual(candidates, 1)
        let retirements = await fixture.cloudflare.retirementCredentials
        XCTAssertTrue(retirements.isEmpty)

        session.setAutostart(true, for: .stable)
        let policy = fixture.manager.experimentalPolicy
        policy.verifiedStart(epoch: policy.epoch)
        try policy.cleanExit()
        let reopened = Manager(settingsURL: fixture.root.appendingPathComponent("settings.json"))
        reopened.settings.dataPath = fixture.root.path
        reopened.publicSharingIPC.update(status: SettingsFixture.capability)
        reopened.sharingSession.updateReadiness()
        XCTAssertTrue(reopened.experimentalPolicy.automaticEligible)
        XCTAssertTrue(reopened.sharingSession.autostart(.stable))
        XCTAssertEqual(reopened.sharingSession.reservation, saved)
        XCTAssertEqual(reopened.sharingSession.cleanupOwner, fixture.old)
        XCTAssertTrue(reopened.sharingSession.waitingForExplicitStart)
        XCTAssertFalse(reopened.sharingSession.busy)
    }

    @MainActor func testZoneAndAccountReplacementUsePreviousOwnerForCleanup() async throws {
        for changeAccount in [false, true] {
            let fixture = try SettingsFixture(changeAccount: changeAccount)
            defer { fixture.close() }
            let session = fixture.manager.sharingSession
            session.setAutostart(true, for: .stable)
            do {
                try await session.saveStableSettings(fixture.destination, provider: fixture.provider("locked-keychain"),
                                                     expected: fixture.old, epoch: session.consentEpoch)
                XCTFail("Expected Keychain failure")
            } catch {
                XCTAssertEqual(session.reservation, fixture.old)
                XCTAssertNil(session.cleanupOwner)
                XCTAssertEqual(session.settingsChange?.provision?.zone, fixture.destination.id)
            }
            try await session.saveStableSettings(fixture.destination, provider: fixture.provider("destination"),
                                                 expected: fixture.old, epoch: session.consentEpoch)
            let saved = try XCTUnwrap(session.reservation)
            XCTAssertNotEqual(saved.tunnel, fixture.old.tunnel)
            XCTAssertEqual(saved.account, fixture.destination.account)
            XCTAssertEqual(saved.zone, fixture.destination.id)
            XCTAssertTrue(saved.origin.hasSuffix(".destination.example"))
            XCTAssertTrue(session.waitingForExplicitStart)
            XCTAssertTrue(session.autostart(.stable))
            XCTAssertNil(session.urls)
            XCTAssertEqual(session.cleanupOwner, fixture.old)
            let persisted = try JSONDecoder().decode(CloudflareProvider.Reservation.self,
                                                       from: Data(contentsOf: fixture.storage.appendingPathComponent("stable.json")))
            XCTAssertEqual(persisted.explicitStartRequired, true)
            XCTAssertTrue(fixture.commands.allSatisfy { $0 == "status" })

            do {
                try await session.cleanupStableSettings(provider: fixture.provider("destination"), expected: fixture.old)
                XCTFail("Expected previous-owner authorization failure")
            } catch {
                XCTAssertEqual(session.reservation, saved)
                XCTAssertEqual(session.cleanupOwner, fixture.old)
            }
            try await session.cleanupStableSettings(provider: fixture.provider("previous"), expected: fixture.old)
            XCTAssertNil(session.cleanupOwner)
            XCTAssertEqual(session.reservation, saved)
            let deletes = await fixture.cloudflare.retirementCredentials
            XCTAssertEqual(deletes, ["previous", "previous"])
        }
    }
}

@MainActor private final class SettingsFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let storage: URL
    let manager: Manager
    let old: CloudflareProvider.Reservation
    let zone: CloudflareProvider.Zone
    let destination: CloudflareProvider.Zone
    let cloudflare: SettingsCloudflareFixture
    var commands: [String] = []
    var coreState = "off"

    static let capability: [String: Any] = [
            "ready": true, "lifecycle": "open", "sharingBridge": ["protocol": 2, "priorityStop": true],
            "sharing": ["protocol": 2, "priorityStop": true, "ingress": "loopback-tls",
                        "proof": "manager-https-v2", "instance": "fixture", "modes": ["stable"]]
        ]

    init(changeAccount: Bool = false) throws {
        storage = root.appendingPathComponent(".public-sharing")
        let account = String(repeating: "a", count: 32)
        zone = .init(account: account, id: String(repeating: "b", count: 32), domain: "original.example")
        destination = .init(account: changeAccount ? String(repeating: "d", count: 32) : account,
                            id: String(repeating: "c", count: 32), domain: "destination.example")
        let tunnel = UUID().uuidString.lowercased()
        let name = "switchboard-" + UUID().uuidString.lowercased()
        old = .init(zone: zone.id, account: account, tunnel: tunnel, dnsRecord: String(repeating: "e", count: 32),
                    origin: "https://\(name).\(zone.domain)", ingress: "https://127.0.0.1:1234",
                    managementVersion: UUID(), tunnelName: name)
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
        try JSONEncoder().encode(old).write(to: storage.appendingPathComponent("stable.json"))
        UserDefaults.standard.set("stable", forKey: "public-sharing:" + storage.path + ":mode")
        manager = Manager(settingsURL: root.appendingPathComponent("settings.json"))
        cloudflare = SettingsCloudflareFixture(old: old, oldZone: zone, destination: destination,
                                               caPath: storage.appendingPathComponent("origin-ca.pem").path)
        manager.settings.dataPath = root.path
        manager.publicSharingIPC.update(status: Self.capability)
        manager.experimentalPolicy.setEnabled(true)
        let session = manager.sharingSession
        session.updateReadiness()
        let keychain = FixtureKeychain()
        let selfVersion = try XCTUnwrap(old.managementVersion).uuidString
        session.readManagement = { keychain.read($0) ?? ($0.hasSuffix(selfVersion) ? "previous" : nil) }
        session.saveManagement = { try keychain.save($0, $1) }
        session.saveConnector = { try keychain.save($0, $1) }
        session.readConnector = { keychain.read($0) }
        session.removeCredential = { keychain.remove($0) }
        manager.accountCommandWriter = { [weak self] command in
            guard let self, let payload = command["payload"] as? [String: Any],
                  let operation = payload["operation"] as? String,
                  let id = command["requestId"] as? String else { return false }
            commands.append(operation)
            manager.receive(Data("{\"event\":\"sharing-result\",\"requestId\":\"\(id)\",\"state\":\"\(coreState)\"}\n".utf8))
            return true
        }
    }

    func provider(_ token: String) -> CloudflareProvider {
        let cloudflare = cloudflare
        return CloudflareProvider(token: token) { try await cloudflare.handle($0) }
    }

    func close() {
        manager.accountCommandWriter = nil
        for suffix in [":mode", ":autostart:stable"] {
            UserDefaults.standard.removeObject(forKey: "public-sharing:" + storage.path + suffix)
        }
        try? FileManager.default.removeItem(at: root)
    }
}

private final class FixtureKeychain: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]
    func read(_ key: String) -> String? { lock.withLock { values[key] } }
    func save(_ value: String, _ key: String) throws {
        guard value != "locked-keychain" else { throw URLError(.resourceUnavailable) }
        lock.withLock { values[key] = value }
    }
    func remove(_ key: String) { lock.withLock { values[key] = nil } }
}

actor SettingsCloudflareFixture {
    let old: CloudflareProvider.Reservation
    let oldZone: CloudflareProvider.Zone
    let destination: CloudflareProvider.Zone
    let caPath: String
    let candidateTunnel = UUID().uuidString.lowercased()
    let recordID = String(repeating: "f", count: 32)
    var candidateName: String?
    var tunnelCreates = 0
    var candidateRecord: [String: String]?
    var temporaryRecords: [String: [String: String]] = [:]
    var retirementCredentials: [String] = []
    var oldDNSExists = true
    var oldTunnelExists = true

    init(old: CloudflareProvider.Reservation, oldZone: CloudflareProvider.Zone,
         destination: CloudflareProvider.Zone, caPath: String) {
        self.old = old
        self.oldZone = oldZone
        self.destination = destination
        self.caPath = caPath
    }

    func handle(_ request: URLRequest) throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(request.url)
        let authorization = try XCTUnwrap(request.value(forHTTPHeaderField: "Authorization"))
        let token = String(authorization.dropFirst("Bearer ".count))
        let oldHost = try XCTUnwrap(URL(string: old.origin)?.host)
        let touchesOld = url.path.contains("/zones/\(old.zone)") || url.path.contains("/cfd_tunnel/\(old.tunnel)")
        var status = 200
        let result: Any
        switch (request.httpMethod, url.lastPathComponent) {
        case (_, _) where touchesOld && token == "destination":
            result = [:] as [String: String]
            status = 403
        case ("GET", old.zone), ("GET", destination.id):
            let zone = url.lastPathComponent == old.zone ? oldZone : destination
            result = ["id": zone.id, "account": ["id": zone.account], "name": zone.domain, "status": "active"]
        case ("GET", "token"): result = "connector"
        case ("GET", "dns_records"):
            let name = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "name" })?.value
            if name == oldHost, oldDNSExists {
                result = [["name": oldHost, "id": old.dnsRecord, "type": "CNAME", "content": old.tunnel + ".cfargotunnel.com"]]
            } else if let record = candidateRecord, record["name"] == name {
                result = [record]
            } else {
                result = name.flatMap { temporaryRecords[$0] }.map { [$0] } ?? []
            }
        case ("POST", "dns_records"):
            var record = try payload(request).reduce(into: [String: String]()) { fields, next in
                fields[next.key] = next.value as? String
            }
            record["id"] = recordID
            let name = try XCTUnwrap(record["name"])
            if record["type"] == "TXT" {
                if token == "read-only" {
                    status = 403
                } else {
                    temporaryRecords[name] = record
                    if token == "lost-replies" { throw URLError(.timedOut) }
                }
            } else {
                candidateRecord = record
            }
            result = record
        case ("DELETE", recordID):
            temporaryRecords.removeAll()
            if token == "lost-replies" { throw URLError(.timedOut) }
            result = ["id": recordID]
        case ("GET", "cfd_tunnel"):
            result = candidateName.map { [["name": $0, "id": candidateTunnel]] } ?? []
        case ("POST", "cfd_tunnel"):
            let name = try XCTUnwrap(payload(request)["name"] as? String)
            candidateName = name
            tunnelCreates += 1
            result = ["name": name, "id": candidateTunnel]
        case ("PUT", "configurations"): result = ["version": 1]
        case ("GET", "configurations"):
            let host = touchesOld ? oldHost : try XCTUnwrap(candidateRecord?["name"])
            result = ["config": ["ingress": [
                ["hostname": host, "service": old.ingress,
                 "originRequest": ["originServerName": SharingIdentity.serverName, "caPool": caPath]],
                ["service": "http_status:404"]
            ]]]
        case ("GET", old.tunnel):
            result = tunnelRecord()
        case ("GET", "connections"):
            result = [] as [String]
        case ("DELETE", old.dnsRecord):
            retirementCredentials.append(token)
            oldDNSExists = false
            result = ["id": old.dnsRecord]
        case ("DELETE", old.tunnel):
            retirementCredentials.append(token)
            oldTunnelExists = false
            result = tunnelRecord()
        default: throw URLError(.badURL)
        }
        return (try JSONSerialization.data(withJSONObject: ["success": status == 200, "result": result]),
                try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)))
    }

    private func payload(_ request: URLRequest) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
    }

    private func tunnelRecord() -> [String: Any] {
        ["id": old.tunnel, "name": old.tunnelName ?? "", "deleted_at": oldTunnelExists ? NSNull() : "fixture" as Any]
    }
}
