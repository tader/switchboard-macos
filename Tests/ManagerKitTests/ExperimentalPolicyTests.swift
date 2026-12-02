import AppKit
import Darwin
import SwiftUI
import XCTest
@testable import ManagerKit

final class ExperimentalPolicyTests: XCTestCase {
    private func root() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @MainActor func testMissingInvalidAndInterruptedPolicyFailClosed() throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("policy.json")
        let policy = ExperimentalPolicy(file: file)
        XCTAssertFalse(policy.enabled)
        policy.setEnabled(true)
        XCTAssertTrue(policy.enabled)
        XCTAssertTrue(policy.waitingForStart)
        policy.verifiedStart(epoch: policy.epoch)
        XCTAssertTrue(policy.automaticEligible)
        policy.beginExit()
        XCTAssertFalse(policy.allowsActivation)
        XCTAssertThrowsError(try policy.protectIngress(instance: "late-start", owner: nil))
        policy.cancelExit()
        XCTAssertTrue(policy.allowsActivation)
        let interrupted = ExperimentalPolicy(file: file)
        XCTAssertFalse(interrupted.enabled)
        XCTAssertTrue(interrupted.interrupted)
        XCTAssertTrue(interrupted.shutdownPending)
        XCTAssertFalse(interrupted.automaticEligible)
        try Data("broken".utf8).write(to: file)
        let invalid = ExperimentalPolicy(file: file)
        XCTAssertFalse(invalid.enabled)
        XCTAssertTrue(invalid.savingFailed)
        XCTAssertFalse(invalid.canEnable)
    }

    @MainActor func testCleanExitPreservesConsentAndOnlyVerifiedExplicitStartEnablesAutostart() throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("policy.json")
        let policy = ExperimentalPolicy(file: file)
        policy.setEnabled(true)
        try policy.cleanExit()
        let relaunched = ExperimentalPolicy(file: file)
        XCTAssertTrue(relaunched.enabled)
        XCTAssertFalse(relaunched.automaticEligible)
        let epoch = relaunched.epoch
        relaunched.verifiedStart(epoch: UUID())
        XCTAssertFalse(relaunched.automaticEligible)
        relaunched.write = { _, _ in throw POSIXError(.EACCES) }
        relaunched.verifiedStart(epoch: epoch)
        XCTAssertFalse(relaunched.automaticEligible)
        XCTAssertTrue(relaunched.hasEligibilityRetry)
        relaunched.write = DurableFile.write
        relaunched.retryEligibility()
        XCTAssertTrue(relaunched.automaticEligible)
        try relaunched.cleanExit()
        XCTAssertTrue(ExperimentalPolicy(file: file).automaticEligible)
    }

    @MainActor func testFailedOptOutWriteCannotRestoreConsentAfterCrashAndRetriesAreIndependent() throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("policy.json")
        let policy = ExperimentalPolicy(file: file)
        policy.setEnabled(true)
        let oldEpoch = policy.epoch
        var shutdowns = 0
        policy.onDisable = { shutdowns += 1 }
        policy.write = { _, _ in throw POSIXError(.EACCES) }
        policy.setEnabled(false)
        XCTAssertFalse(policy.enabled)
        XCTAssertEqual(shutdowns, 1)
        XCTAssertTrue(policy.savingFailed)
        XCTAssertTrue(policy.shutdownPending)
        XCTAssertFalse(policy.canEnable)
        policy.verifiedStart(epoch: oldEpoch)
        XCTAssertFalse(policy.automaticEligible)
        let crashed = ExperimentalPolicy(file: file)
        XCTAssertFalse(crashed.enabled)
        XCTAssertTrue(crashed.interrupted)
        policy.shutdownFinished(true)
        XCTAssertFalse(policy.shutdownPending)
        XCTAssertTrue(policy.savingFailed)
        policy.write = DurableFile.write
        policy.saveOff()
        XCTAssertEqual(shutdowns, 1)
        XCTAssertTrue(policy.canEnable)
        policy.setEnabled(true)
        XCTAssertFalse(policy.automaticEligible)
        policy.setEnabled(false)
        policy.saveOff()
        XCTAssertTrue(policy.shutdownPending)
        XCTAssertFalse(policy.canEnable)
        XCTAssertThrowsError(try policy.cleanExit())
        policy.shutdownFinished(true)
        XCTAssertTrue(policy.canEnable)
    }

    @MainActor func testFailedSessionProtectionAndOptInNeverOpenGate() throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("blocked")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let policy = ExperimentalPolicy(file: directory)
        XCTAssertFalse(policy.enabled)
        XCTAssertTrue(policy.savingFailed)
        policy.setEnabled(true)
        XCTAssertFalse(policy.enabled)
        let healthy = ExperimentalPolicy(file: root.appendingPathComponent("policy.json"))
        healthy.write = { _, _ in throw POSIXError(.EACCES) }
        healthy.setEnabled(true)
        XCTAssertFalse(healthy.enabled)
        XCTAssertEqual(healthy.message, "Switchboard couldn’t save your opt-in. Try turning on experimental features again.")
    }

    @MainActor func testDefaultOffNavigationQueuedMenuAndAlreadyOpenMenu() async throws {
        _ = NSApplication.shared
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let manager = Manager(settingsURL: root.appendingPathComponent("settings.json"))
        let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        defer { NSStatusBar.system.removeStatusItem(status) }
        let controller = MenuBarController(statusItem: status, manager: manager, showSettings: {}, quit: {})
        manager.onChange = { controller.refresh() }
        XCTAssertFalse(controller.makeMenu().items.contains { $0.title.contains("Public Sharing") })
        manager.settingsEditor.pane = .sharing
        XCTAssertEqual(manager.settingsEditor.pane, .advanced)
        manager.experimentalPolicy.setEnabled(true)
        let menu = controller.makeMenu()
        let sharing = try XCTUnwrap(menu.items.first { $0.title.contains("Public Sharing") })
        XCTAssertTrue(ExperimentalIcon.fallback().isTemplate)
        XCTAssertEqual(ExperimentalIcon.fallback().size, NSSize(width: 16, height: 16))
        XCTAssertNotNil(sharing.image)
        XCTAssertTrue(sharing.image?.isTemplate == true)
        XCTAssertNotNil(NSImage(systemSymbolName: "flask", accessibilityDescription: nil))
        status.menu = menu
        manager.openPublicSharing()
        XCTAssertEqual(manager.settingsEditor.pane, .sharing)
        manager.experimentalPolicy.setEnabled(false)
        XCTAssertEqual(manager.settingsEditor.pane, .advanced)
        XCTAssertFalse(menu.items.contains { $0.title.contains("Public Sharing") })
        _ = NSApp.sendAction(try XCTUnwrap(sharing.action), to: sharing.target, from: sharing)
        XCTAssertEqual(manager.settingsEditor.pane, .advanced)
        XCTAssertNil(manager.sharingSession.urls)
        for _ in 0..<50 {
            if !manager.experimentalPolicy.stopping { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(manager.experimentalPolicy.canEnable)
    }

    @MainActor func testLateProviderReplyCannotCauseAnotherMutation() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let policy = ExperimentalPolicy(file: root.appendingPathComponent("policy.json"))
        policy.setEnabled(true)
        let epoch = policy.epoch
        let entered = expectation(description: "request")
        let transport = DelayedProvider()
        let provider = CloudflareProvider(token: "fixture", fixtureTransport: { request in
            entered.fulfill()
            return await transport.reply(request)
        }).fenced {
            guard policy.enabled, policy.epoch == epoch else { throw PublicSharingIPCError.interrupted }
        }
        let attempt = Task {
            try await provider.verify(account: String(repeating: "a", count: 32), zone: String(repeating: "b", count: 32))
        }
        await fulfillment(of: [entered], timeout: 1)
        policy.setEnabled(false)
        await transport.finish()
        do { _ = try await attempt.value; XCTFail("Stale provider result escaped the consent fence") } catch { }
        XCTAssertFalse(policy.enabled)
    }

    @MainActor func testReusedPIDDoesNotSignalUnrelatedProcess() async throws {
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/bin/sleep"); process.arguments = ["30"]
        try process.run()
        defer { if process.isRunning { process.terminate(); process.waitUntilExit() } }
        let identity = try XCTUnwrap(OwnedProcess.read(process.processIdentifier))
        let reused = OwnedProcess(pid: identity.pid, seconds: identity.seconds + 1, microseconds: identity.microseconds, uid: identity.uid)
        XCTAssertTrue(reused.exited)
        reused.signal(SIGKILL)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(process.isRunning)
    }
}

private actor DelayedProvider {
    var continuation: CheckedContinuation<(Data, URLResponse), Never>?
    var request: URLRequest?
    var finished = false
    func reply(_ request: URLRequest) async -> (Data, URLResponse) {
        self.request = request
        return await withCheckedContinuation { continuation = $0; if finished { finish() } }
    }
    func finish() {
        finished = true
        guard let url = request?.url else { return }
        let data = Data("{\"success\":true,\"result\":{\"id\":\"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\",\"name\":\"example.com\",\"status\":\"active\",\"account\":{\"id\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"}}}".utf8)
        continuation?.resume(returning: (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!))
        continuation = nil
    }
}
