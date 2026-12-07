import Foundation
import XCTest
@testable import ManagerKit

@MainActor private final class CoreProofFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let manager: Manager
    let process = Process()
    let input = Pipe(), output = Pipe()
    var buffer = Data()
    var pending: [String: CheckedContinuation<Data, Error>] = [:]
    var forward = false
    var replace = false
    var commits = 0

    init(core: String, node: String) throws {
        manager = Manager(settingsURL: root.appendingPathComponent("settings.json"))
        manager.settings.dataPath = root.appendingPathComponent("data").path
        manager.settings.statePath = root.appendingPathComponent("state").path
        try FileManager.default.createDirectory(at: root.appendingPathComponent("data"), withIntermediateDirectories: true)
        manager.experimentalPolicy.setEnabled(true)
        manager.phase = "Running"
        process.executableURL = URL(fileURLWithPath: node)
        process.arguments = ["--disable-warning=ExperimentalWarning", "test/fixtures/proof-attribution/bridge.ts"]
        process.currentDirectoryURL = URL(fileURLWithPath: core)
        var env = ProcessInfo.processInfo.environment
        env["SWITCHBOARD_DATA_DIR"] = manager.settings.dataPath
        env["SWITCHBOARD_PUBLIC_URL"] = "http://localhost:8770"
        env["SWITCHBOARD_WATCH_PLUGINS"] = "false"
        process.environment = env; process.standardInput = input; process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        manager.accountCommandWriter = { [weak self] value in
            guard let self else { return false }
            if (value["payload"] as? [String: Any])?["operation"] as? String == "commit" { commits += 1 }
            return write(value)
        }
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let bytes = handle.availableData
            if bytes.isEmpty { handle.readabilityHandler = nil; return }
            Task { @MainActor [weak self] in self?.receive(bytes) }
        }
        try process.run()
    }

    func write(_ value: [String: Any]) -> Bool {
        guard let data = try? JSONSerialization.data(withJSONObject: value) else { return false }
        do { try input.fileHandleForWriting.write(contentsOf: data + Data([10])); return true } catch { return false }
    }

    func receive(_ data: Data) {
        buffer.append(data)
        while let end = buffer.firstIndex(of: 10) {
            let line = Data(buffer.prefix(upTo: end)); buffer.removeSubrange(...end)
            guard let reply = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            if let id = reply["requestId"] as? String, let continuation = pending.removeValue(forKey: id) {
                continuation.resume(returning: line)
            } else { manager.receive(line + Data([10])) }
        }
    }

    func probe(_ url: URL) async throws -> (Int, Data) {
        let id = UUID().uuidString
        let reply = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            pending[id] = continuation
            if !write(["requestId": id, "payload": ["operation": "fixture-proof", "url": url.absoluteString,
                                                     "forward": forward, "replace": replace]]) {
                pending.removeValue(forKey: id)?.resume(throwing: URLError(.cannotConnectToHost))
            }
        }
        guard let object = try JSONSerialization.jsonObject(with: reply) as? [String: Any],
              let status = object["status"] as? Int, let body = object["body"] as? String else { throw URLError(.badServerResponse) }
        return (status, Data(body.utf8))
    }

    func close() async {
        manager.accountCommandWriter = nil
        try? input.fileHandleForWriting.close()
        for _ in 0..<100 {
            if !process.isRunning { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        if process.isRunning { process.terminate(); process.waitUntilExit() }
        output.fileHandleForReading.readabilityHandler = nil
        for continuation in pending.values { continuation.resume(throwing: URLError(.cancelled)) }
        pending.removeAll()
        let key = "public-sharing:" + root.appendingPathComponent("data/.public-sharing").path + ":mode"
        UserDefaults.standard.removeObject(forKey: key)
        try? FileManager.default.removeItem(at: root)
    }
}

private final class CoreProofURLProtocol: URLProtocol, @unchecked Sendable {
    @MainActor static var fixture: CoreProofFixture?
    private let lock = NSLock()
    private var work: Task<Void, Never>?
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "fixture.example.com" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        lock.lock()
        work = Task { @Sendable [self] in
            do {
                guard let fixture = await Self.fixture else { throw URLError(.cannotConnectToHost) }
                let (status, body) = try await fixture.probe(request.url!)
                guard !Task.isCancelled else { return }
                client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status,
                    httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: body)
                client?.urlProtocolDidFinishLoading(self)
            } catch { client?.urlProtocol(self, didFailWithError: error) }
        }
        lock.unlock()
    }
    override func stopLoading() { lock.lock(); work?.cancel(); work = nil; lock.unlock() }
}

final class ProofAttributionIntegrationTests: XCTestCase {
    @MainActor func testNativeStartUsesReceiptFromRealCoreLoopbackForBoth404sAndSuccess() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let core = env["SWITCHBOARD_TEST_ATTRIBUTION_CORE"], let node = env["SWITCHBOARD_TEST_ATTRIBUTION_NODE"] else {
            throw XCTSkip("Set attribution core checkout and Node paths for the cross-repository loopback fixture")
        }
        for scenario in ["unseen", "seen", "success"] {
            let fixture = try CoreProofFixture(core: core, node: node)
            let manager = fixture.manager
            CoreProofURLProtocol.fixture = fixture
            func wait(_ condition: () -> Bool) async throws {
                for _ in 0..<400 {
                    if condition() { return }
                    try await Task.sleep(for: .milliseconds(20))
                }
                XCTFail("Private core fixture did not settle")
            }
            do {
                try await wait { manager.publicSharingIPC.capability != nil }
                let identity = try SharingIdentity.generate(in: fixture.root)
                let prepared = try await manager.sharingCommand("prepare", mode: .stable,
                    parameters: ["cert": identity.certificate, "key": identity.privateKey])
                _ = try await manager.sharingCommand("stop")
                let directory = fixture.root.appendingPathComponent("data/.public-sharing")
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let reservation = CloudflareProvider.Reservation(zone: String(repeating: "a", count: 32),
                    account: String(repeating: "b", count: 32), tunnel: "2779999d-22fd-4810-812c-2e0195528095",
                    dnsRecord: String(repeating: "c", count: 32), origin: "https://fixture.example.com",
                    ingress: try XCTUnwrap(prepared.ingressUrl))
                try JSONEncoder().encode(reservation).write(to: directory.appendingPathComponent("stable.json"))
                let helper = fixture.root.appendingPathComponent("fixture-helper")
                try "#!/bin/bash\nwhile true; do sleep .05; done\n".write(to: helper, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
                let session = SharingSession(manager: manager)
                session.updateReadiness(); await session.select(.stable)
                session.loadIdentity = { _, _ in identity }
                session.readConnector = { _ in "synthetic-token" }; session.installHelper = { _ in helper }
                fixture.forward = scenario != "unseen"; fixture.replace = scenario == "seen"
                manager.sharingPublication = { _, _ in }
                manager.sharingProof = { origin, probe, expected, expiry in
                    let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [CoreProofURLProtocol.self]
                    try await PublicSharingProof.verify(origin: origin, probe: probe, expected: expected,
                                                         expiresAt: expiry, configuration: config)
                }
                manager.sharingDiscovery = { origin in
                    let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [CoreProofURLProtocol.self]
                    try await PublicSharingProof.verifyDiscovery(origin: origin, configuration: config)
                }
                session.start(); try await wait { !session.busy }
                if scenario == "success" {
                    XCTAssertEqual(session.status, "Online"); XCTAssertEqual(fixture.commits, 1)
                    XCTAssertEqual(session.urls?.web, reservation.origin + "/")
                } else {
                    XCTAssertEqual(session.status, "Off"); XCTAssertNil(session.urls); XCTAssertEqual(fixture.commits, 0)
                    let log = try String(contentsOf: URL(fileURLWithPath: manager.settings.statePath).appendingPathComponent("manager.log"), encoding: .utf8)
                    XCTAssertTrue(log.contains("reason=http-404")); XCTAssertTrue(log.contains("core-proof=" + scenario))
                    for secret in [fixture.root.path, reservation.origin, "synthetic-token"] { XCTAssertFalse(log.contains(secret)) }
                }
                let stopped = await session.stop(); XCTAssertTrue(stopped)
                XCTAssertEqual(session.reservation, reservation)
            } catch {
                CoreProofURLProtocol.fixture = nil; await fixture.close(); throw error
            }
            CoreProofURLProtocol.fixture = nil; await fixture.close()
        }
    }
}
