import CryptoKit
import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import ManagerKit

private final class ProofURLProtocol: URLProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var work: Task<Void, Never>?

    override class func canInit(with request: URLRequest) -> Bool {
        ["fixture.trycloudflare.com", "retry.trycloudflare.com", "wrong-discovery.trycloudflare.com"]
            .contains(request.url?.host ?? "")
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        lock.lock()
        work = Task { @Sendable [self] in
            let scenario = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first?.value
            if scenario == "stall" { return }
            if scenario == "delayed" {
                do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            if scenario == "dns" {
                client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
                return
            }
            let body: String
            let issuer = request.url?.host == "wrong-discovery.trycloudflare.com"
                ? "https://wrong.example.com" : "https://" + request.url!.host!
            switch request.url?.path {
            case "/.well-known/oauth-authorization-server": body = "{\"issuer\":\"\(issuer)\"}"
            case "/.well-known/oauth-protected-resource/mcp":
                body = "{\"resource\":\"\(issuer)/mcp\",\"authorization_servers\":[\"\(issuer)\"]}"
            default: body = scenario == "mismatch" ? "wrong" : "fixture-proof"
            }
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200,
                httpVersion: "HTTP/1.1", headerFields: ["Content-Length": String(body.utf8.count)])!,
                cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        lock.unlock()
    }

    override func stopLoading() {
        lock.lock()
        work?.cancel()
        work = nil
        lock.unlock()
    }
}

private final class DoHURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var replies: [String] = []
    nonisolated(unsafe) static var queries = 0

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "cloudflare-dns.com" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.queries += 1
        guard !Self.replies.isEmpty else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let body = Self.replies.removeFirst()
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200,
            httpVersion: "HTTP/1.1", headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class PublicSharingProofTests: XCTestCase {
    func testPublicationWaitsForCloudflareResolverAnswer() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DoHURLProtocol.self]
        let origin = URL(string: "https://fresh.trycloudflare.com")!
        DoHURLProtocol.queries = 0
        DoHURLProtocol.replies = [#"{"Status":3}"#, #"{"Status":3}"#,
                                  #"{"Status":0,"Answer":[{"type":1,"data":"104.16.230.132"}]}"#]
        try await PublicSharingProof.awaitPublication(origin: origin, timeout: 10, configuration: configuration)
        XCTAssertEqual(DoHURLProtocol.queries, 3)

        // An unreachable resolver must not delay verification.
        DoHURLProtocol.queries = 0
        DoHURLProtocol.replies = []
        let start = Date()
        try await PublicSharingProof.awaitPublication(origin: origin, timeout: 10, configuration: configuration)
        XCTAssertEqual(DoHURLProtocol.queries, 1)
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
    }

    private static func verify(_ scenario: String, expiresIn: TimeInterval = 30) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ProofURLProtocol.self]
        try await PublicSharingProof.verify(origin: URL(string: "https://fixture.trycloudflare.com")!,
            probe: "https://fixture.trycloudflare.com/.well-known/switchboard-ingress-proof?challenge=" + scenario,
            expected: "fixture-proof", expiresAt: Date().addingTimeInterval(expiresIn), configuration: configuration)
    }

    func testNativeDNSFailureHasActionableFeedback() async throws {
        do {
            try await Self.verify("dns")
            XCTFail("DNS failure verified a public URL")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .cannotFindHost)
            XCTAssertTrue(PublicSharingProof.failureMessage(for: error)?.contains("DNS") == true)
        }
    }

    func testDelayedSuccessAndWrongProof() async throws {
        try await Self.verify("delayed")
        do {
            try await Self.verify("mismatch")
            XCTFail("Wrong response verified a public URL")
        } catch PublicSharingProofError.unexpectedResponse {}
    }

    func testNativeDiscoveryRequiresTheVerifiedOrigin() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ProofURLProtocol.self]
        try await PublicSharingProof.verifyDiscovery(origin: URL(string: "https://fixture.trycloudflare.com")!,
                                                     configuration: configuration)
        do {
            try await PublicSharingProof.verifyDiscovery(origin: URL(string: "https://wrong-discovery.trycloudflare.com")!,
                                                         configuration: configuration)
            XCTFail("Mismatched discovery verified a public URL")
        } catch PublicSharingProofError.discoveryMismatch {}
    }

    func testMissingResponseRespectsRemainingProofDeadline() async throws {
        let start = Date()
        let attempt = Task { @Sendable in try await Self.verify("stall", expiresIn: 2.2) }
        let watchdog = Task { @Sendable in
            try await Task.sleep(for: .seconds(4))
            attempt.cancel()
        }
        defer { watchdog.cancel() }
        do {
            try await attempt.value
            XCTFail("A missing response verified a public URL")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .timedOut)
            XCTAssertLessThan(Date().timeIntervalSince(start), 3)
        }
    }

    func testCancellationInterruptsNativeRequest() async throws {
        let attempt = Task { @Sendable in try await Self.verify("stall") }
        try await Task.sleep(for: .milliseconds(100))
        let start = Date()
        attempt.cancel()
        do {
            try await attempt.value
            XCTFail("Cancelled request verified a public URL")
        } catch {
            XCTAssertLessThan(Date().timeIntervalSince(start), 1)
        }
    }
}

@MainActor private final class InstantVerificationFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let manager: Manager
    var session: SharingSession { manager.sharingSession }
    var scenario = "dns"
    var proofLifetime: TimeInterval = 2.8
    var calls: [String] = []
    private var generation = ""
    private var origin = "https://fixture.trycloudflare.com"

    init(modes: [String] = ["instant"]) throws {
        manager = Manager(settingsURL: root.appendingPathComponent("settings.json"))
        manager.settings.dataPath = root.appendingPathComponent("data").path
        manager.settings.statePath = root.appendingPathComponent("state").path
        manager.phase = "Running"
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        manager.experimentalPolicy.setEnabled(true)
        try setHelperOrigin(origin)
        let helper = root.appendingPathComponent("helper")
        session.installHelper = { _ in helper }
        let cert = Data("fixture certificate".utf8)
        session.loadIdentity = { _, _ in
            SharingIdentity(certificate: "-----BEGIN CERTIFICATE-----\n" + cert.base64EncodedString() +
                            "\n-----END CERTIFICATE-----", privateKey: "fixture")
        }
        let fingerprint = SHA256.hash(data: cert).map { String(format: "%02X", $0) }.joined(separator: ":")
        manager.sharingProof = { origin, probe, expected, expiry in
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [ProofURLProtocol.self]
            try await PublicSharingProof.verify(origin: origin, probe: probe, expected: expected,
                                                 expiresAt: expiry, configuration: config)
        }
        manager.sharingDiscovery = { origin in
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [ProofURLProtocol.self]
            try await PublicSharingProof.verifyDiscovery(origin: origin, configuration: config)
        }
        manager.sharingPublication = { _, _ in }
        manager.accountCommandWriter = { [weak self] command in
            guard let self, let payload = command["payload"] as? [String: Any],
                  let id = command["requestId"] as? String,
                  let operation = payload["operation"] as? String else { return false }
            calls.append(operation)
            var reply: [String: Any] = ["event": "sharing-result", "requestId": id]
            switch operation {
            case "prepare":
                generation = UUID().uuidString
                reply.merge(["generation": generation, "ingressUrl": "https://127.0.0.1:1234",
                             "fingerprint256": fingerprint]) { _, new in new }
            case "stage":
                reply.merge(["generation": generation, "expectedResponse": "fixture-proof",
                             "probeUrl": origin + "/.well-known/switchboard-ingress-proof?challenge=" + scenario,
                             "expiresAt": Date().addingTimeInterval(proofLifetime).timeIntervalSince1970 * 1000]) { _, new in new }
            case "commit":
                reply.merge(["state": "online", "generation": generation, "mode": "instant",
                             "urls": ["web": origin + "/", "api": origin + "/api", "mcp": origin + "/mcp"]]) { _, new in new }
            case "stop", "revoke": reply["state"] = "off"
            default: return false
            }
            guard let data = try? JSONSerialization.data(withJSONObject: reply) else { return false }
            manager.receive(data + Data([10]))
            return true
        }
        manager.receive(try JSONSerialization.data(withJSONObject: [
            "event": "status", "ready": true, "attention": 0, "lifecycle": "open",
            "sharingBridge": ["protocol": 2, "priorityStop": true],
            "sharing": ["protocol": 2, "priorityStop": true, "ingress": "loopback-tls",
                        "proof": "manager-https-v2", "instance": "fixture", "modes": modes]
        ]) + Data([10]))
    }

    func setHelperOrigin(_ value: String) throws {
        origin = value
        let helper = root.appendingPathComponent("helper")
        try """
        #!/bin/bash
        printf '%s\\n' '{"message":"| \(value) |"}'
        while true; do sleep .05; done
        """.write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
    }

    func setHelperRateLimited() throws {
        try """
        #!/bin/bash
        printf '%s' 'quick tunnel provisioning failed with status 429: synthetic refusal'
        exit 1
        """.write(to: root.appendingPathComponent("helper"), atomically: true, encoding: .utf8)
    }

    func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<400 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Local sharing fixture did not settle")
    }

    func cleanup() async {
        _ = await session.stop()
        for suffix in [":mode", ":autostart:instant", ":autostart:stable"] {
            UserDefaults.standard.removeObject(forKey: "public-sharing:" +
                URL(fileURLWithPath: manager.settings.dataPath).appendingPathComponent(".public-sharing").path + suffix)
        }
        try? FileManager.default.removeItem(at: root)
    }
}

final class InstantVerificationTests: XCTestCase {
    @MainActor func testSwitchToStableSetupClearsPriorInstantProvisioningFailure() async throws {
        let fixture = try InstantVerificationFixture(modes: ["instant", "stable"])
        try fixture.setHelperRateLimited()
        fixture.session.start()
        try await fixture.waitUntil { !fixture.session.busy }
        XCTAssertTrue(fixture.session.failure?.contains("Cloudflare is limiting") == true)

        await fixture.session.select(.stable)
        XCTAssertEqual(fixture.session.mode, .stable)
        XCTAssertNil(fixture.session.failure)
        XCTAssertNil(fixture.session.reservation)
        XCTAssertNil(fixture.session.urls)
        XCTAssertEqual(fixture.session.status, "Off")
        XCTAssertFalse(fixture.session.canStart)
        XCTAssertFalse(fixture.session.canStop)
        XCTAssertTrue(fixture.manager.canOpenBrowser)
        XCTAssertFalse(fixture.calls.contains("stage"))
        XCTAssertFalse(fixture.calls.contains("commit"))
        try await captureFeedback(fixture.session, name: "stable-setup-after-refusal", height: 600)
        await fixture.cleanup()
    }

    @MainActor func testProvisioningRateLimitPreservesLocalAccessAndManualRetry() async throws {
        let fixture = try InstantVerificationFixture()
        try fixture.setHelperRateLimited()
        fixture.session.start()
        try await fixture.waitUntil { !fixture.session.busy }
        XCTAssertTrue(fixture.session.failure?.contains("Cloudflare is limiting") == true)
        XCTAssertFalse(fixture.session.failure?.contains("DNS") == true)
        XCTAssertEqual(fixture.session.status, "Off")
        XCTAssertNil(fixture.session.urls)
        XCTAssertTrue(fixture.session.canStart)
        XCTAssertTrue(fixture.manager.canOpenBrowser)
        XCTAssertFalse(fixture.calls.contains("stage"))
        XCTAssertFalse(fixture.calls.contains("commit"))
        try await captureFeedback(fixture.session, name: "rate-limit")
        fixture.scenario = "delayed"
        try fixture.setHelperOrigin("https://retry.trycloudflare.com")
        fixture.session.start()
        try await fixture.waitUntil { !fixture.session.busy }
        XCTAssertNil(fixture.session.failure)
        XCTAssertEqual(fixture.session.status, "Online")
        XCTAssertEqual(fixture.session.urls?.web, "https://retry.trycloudflare.com/")
        await fixture.cleanup()
    }

    @MainActor func testDefaultProofBudgetBoundsDNSFailure() async throws {
        let fixture = try InstantVerificationFixture()
        fixture.proofLifetime = 60
        let start = Date()
        fixture.session.start()
        for _ in 0..<550 {
            if !fixture.session.busy { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertGreaterThan(elapsed, 40)
        XCTAssertLessThan(elapsed, 50)
        XCTAssertFalse(fixture.session.busy)
        XCTAssertTrue(fixture.session.failure?.contains("DNS") == true)
        XCTAssertEqual(fixture.session.status, "Off")
        XCTAssertNil(fixture.session.urls)
        XCTAssertTrue(fixture.manager.canOpenBrowser)
        await fixture.cleanup()
    }

    @MainActor func testDNSFailureReturnsOffAndRetryPublishesOnlyVerifiedURLs() async throws {
        let fixture = try InstantVerificationFixture()
        let start = Date()
        fixture.session.start()
        try await fixture.waitUntil { !fixture.session.busy }
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        XCTAssertTrue(fixture.session.failure?.contains("DNS") == true)
        XCTAssertEqual(fixture.session.status, "Off")
        XCTAssertTrue(fixture.session.canStart)
        XCTAssertNil(fixture.session.urls)
        XCTAssertFalse(fixture.calls.contains("commit"))
        XCTAssertTrue(fixture.manager.canOpenBrowser)
        try await captureFeedback(fixture.session, name: "dns")

        fixture.scenario = "delayed"
        try fixture.setHelperOrigin("https://retry.trycloudflare.com")
        fixture.session.start()
        XCTAssertNil(fixture.session.urls)
        try await fixture.waitUntil { !fixture.session.busy }
        XCTAssertNil(fixture.session.failure)
        XCTAssertEqual(fixture.session.status, "Online")
        XCTAssertEqual(fixture.session.urls?.web, "https://retry.trycloudflare.com/")
        XCTAssertEqual(fixture.session.urls?.api, "https://retry.trycloudflare.com/api")
        XCTAssertEqual(fixture.session.urls?.mcp, "https://retry.trycloudflare.com/mcp")
        XCTAssertTrue(fixture.manager.canOpenBrowser)
        await fixture.cleanup()
    }

    @MainActor func testMissingResponseFailsWithinDeadline() async throws {
        let fixture = try InstantVerificationFixture()
        fixture.scenario = "stall"
        let start = Date()
        fixture.session.start()
        try await fixture.waitUntil { !fixture.session.busy }
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        XCTAssertTrue(fixture.session.failure?.contains("timed out") == true)
        XCTAssertEqual(fixture.session.status, "Off")
        XCTAssertNil(fixture.session.urls)
        XCTAssertTrue(fixture.session.canStart)
        XCTAssertTrue(fixture.manager.canOpenBrowser)
        XCTAssertFalse(fixture.calls.contains("commit"))
        await fixture.cleanup()
    }

    @MainActor func testPriorityStopInterruptsMissingResponse() async throws {
        let fixture = try InstantVerificationFixture()
        fixture.scenario = "stall"
        fixture.proofLifetime = 60
        fixture.session.start()
        try await fixture.waitUntil { fixture.calls.contains("stage") }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(fixture.session.canStop)
        try await captureFeedback(fixture.session, name: "checking")
        let start = Date()
        let stopped = await fixture.session.stop()
        XCTAssertTrue(stopped)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
        XCTAssertNil(fixture.session.failure)
        XCTAssertNil(fixture.session.urls)
        XCTAssertEqual(fixture.session.status, "Off")
        XCTAssertTrue(fixture.session.canStart)
        XCTAssertTrue(fixture.manager.canOpenBrowser)
        XCTAssertFalse(fixture.calls.contains("commit"))
        await fixture.cleanup()
    }

    @MainActor private func captureFeedback(_ session: SharingSession, name: String, height: Int = 430) async throws {
        guard let output = ProcessInfo.processInfo.environment["SWITCHBOARD_UI_SNAPSHOT_DIR"] else { return }
        _ = NSApplication.shared
        let directory = URL(fileURLWithPath: output)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for dark in [false, true] {
            for width in [460, 560] {
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                    styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                let host = NSHostingView(rootView: PublicSharingSettings(session: session).padding(24)
                    .frame(width: CGFloat(width), height: CGFloat(height), alignment: .topLeading)
                    .background(Color(nsColor: .windowBackgroundColor))
                    .environment(\.colorScheme, dark ? .dark : .light))
                host.appearance = window.appearance
                window.contentView = host
                window.contentView?.layoutSubtreeIfNeeded()
                window.display()
                try await Task.sleep(for: .milliseconds(100))
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                window.appearance?.performAsCurrentDrawingAppearance { host.cacheDisplay(in: host.bounds, to: bitmap) }
                let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: directory.appendingPathComponent("sharing-\(name)-\(dark ? "dark" : "light")-\(width).png"))
                window.close()
            }
        }
    }
}
