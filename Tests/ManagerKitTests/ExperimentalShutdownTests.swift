import AppKit
import CryptoKit
import Darwin
import SwiftUI
import XCTest
@testable import ManagerKit

final class ExperimentalShutdownTests: XCTestCase {
    @MainActor private func fixture() throws -> (URL, Manager) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var settings = Settings()
        settings.dataPath = root.appendingPathComponent("data").path
        settings.statePath = root.appendingPathComponent("state").path
        try settings.save(root.appendingPathComponent("settings.json"))
        let manager = Manager(settingsURL: root.appendingPathComponent("settings.json"))
        manager.experimentalPolicy.setEnabled(true)
        capability(manager, instance: "original")
        return (root, manager)
    }
    @MainActor private func capability(_ manager: Manager, instance: String) {
        manager.publicSharingIPC.update(status: [
            "ready": true, "lifecycle": "open", "sharingBridge": ["protocol": 2, "priorityStop": true],
            "sharing": ["protocol": 2, "priorityStop": true, "ingress": "loopback-tls", "proof": "manager-https-v2",
                        "instance": instance, "modes": ["instant", "stable"]]
        ])
    }
    @MainActor private func stopReply(_ manager: Manager, urls: Bool = false) {
        manager.accountCommandWriter = { [weak manager] command in
            guard let id = command["requestId"] as? String else { return false }
            var reply: [String: Any] = ["event": "sharing-result", "requestId": id, "state": "off"]
            if urls { reply["urls"] = ["web": "https://bad/", "api": "https://bad/api", "mcp": "https://bad/mcp"] }
            manager?.receive(try! JSONSerialization.data(withJSONObject: reply) + Data([10]))
            return true
        }
    }

    @MainActor func testLostStopStillTearsDownConnectorAndFreshCoreDoesNotProveRetirement() async throws {
        let (root, manager) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let run = root.appendingPathComponent("connector")
        try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
        let helper = root.appendingPathComponent("helper")
        try "#!/bin/bash\ntrap 'sleep .4; exit' TERM\nprintf '%s\\n' '{\"message\":\"| https://test.trycloudflare.com |\"}'\nwhile true; do sleep .02; done\n".write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        try manager.experimentalPolicy.protectIngress(instance: "original", owner: nil)
        try manager.experimentalPolicy.recordLaunch(run)
        let connector = try CloudflaredConnector(helper: helper, directory: run,
            ingress: XCTUnwrap(URL(string: "https://127.0.0.1:1234")), ca: root.appendingPathComponent("ca"))
        manager.sharingSession.attach(connector)
        for _ in 0..<50 {
            if connector.origin != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        manager.accountCommandWriter = { _ in false }
        manager.experimentalPolicy.write = { _, _ in throw POSIXError(.EACCES) }
        manager.experimentalPolicy.setEnabled(false)
        XCTAssertNil(manager.sharingSession.urls)
        XCTAssertFalse(manager.sharingSession.canStart)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(manager.experimentalPolicy.stopping)
        XCTAssertFalse(manager.experimentalPolicy.stopped)
        for _ in 0..<200 {
            if !manager.experimentalPolicy.stopping { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(connector.isRunning)
        XCTAssertTrue(manager.experimentalPolicy.savingFailed)
        XCTAssertTrue(manager.experimentalPolicy.shutdownPending)
        XCTAssertFalse(manager.experimentalPolicy.stopped)
        capability(manager, instance: "replacement")
        stopReply(manager)
        let rejectedStopReplacement = await manager.sharingSession.stop()
        XCTAssertFalse(rejectedStopReplacement)
        manager.experimentalPolicy.write = DurableFile.write
        manager.experimentalPolicy.saveOff()
        XCTAssertTrue(manager.experimentalPolicy.shutdownPending)
        capability(manager, instance: "original")
        stopReply(manager, urls: true)
        let urlsStop = await manager.sharingSession.stop()
        XCTAssertFalse(urlsStop)
        stopReply(manager)
        let confirmedStop = await manager.sharingSession.stop()
        XCTAssertTrue(confirmedStop)
        XCTAssertTrue(manager.experimentalPolicy.stopped)
        XCTAssertTrue(manager.experimentalPolicy.canEnable)
        manager.experimentalPolicy.setEnabled(true)
        XCTAssertFalse(manager.experimentalPolicy.automaticEligible)
    }

    @MainActor func testRecoveryBetweenIntentAndHandleObtainsCreationIdentity() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try ConnectorOwnership().save(root)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", "trap 'exit' TERM; while true; do sleep .05; done", "switchboard-cloudflared", root.path]
        try process.run()
        defer { if process.isRunning { process.terminate(); process.waitUntilExit() } }
        try await Task.sleep(for: .milliseconds(50))
        let original = try XCTUnwrap(OwnedProcess.read(process.processIdentifier))
        let recovered = await ConnectorOwnership.recover(root)
        XCTAssertTrue(recovered)
        XCTAssertTrue(original.exited)
        let saved = try JSONDecoder().decode(ConnectorOwnership.self, from: Data(contentsOf: ConnectorOwnership.file(root)))
        XCTAssertTrue(saved.recovered.contains(original))
    }

    @MainActor func testUnwritableOwnershipJournalStillStopsOwnedProcessAndLeavesInspectorAlone() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
            try? FileManager.default.removeItem(at: root)
        }
        try ConnectorOwnership().save(root)
        func launch(_ marker: String) throws -> Process {
            let process = Process(); process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = ["-c", "trap 'exit' TERM; while true; do sleep .05; done", marker, root.path]
            try process.run(); return process
        }
        let owned = try launch("switchboard-cloudflared")
        let inspector = try launch("unrelated-inspector")
        defer {
            for process in [owned, inspector] where process.isRunning { process.terminate(); process.waitUntilExit() }
        }
        try await Task.sleep(for: .milliseconds(50))
        let identity = try XCTUnwrap(OwnedProcess.read(owned.processIdentifier))
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: root.path)
        let confirmed = await ConnectorOwnership.recover(root)
        XCTAssertFalse(confirmed)
        XCTAssertTrue(identity.exited)
        XCTAssertTrue(inspector.isRunning)
    }

    @MainActor func testLegacyUpgradeStopsOwnedSurvivorWithoutRemovingStableConfiguration() async throws {
        let (root, initial) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        var settings = initial.settings; settings.configured = true
        try settings.save(initial.settingsURL)
        let sharing = URL(fileURLWithPath: settings.dataPath).appendingPathComponent(".public-sharing")
        try FileManager.default.createDirectory(at: sharing, withIntermediateDirectories: true)
        let stable = Data("retained fixture configuration".utf8)
        try stable.write(to: sharing.appendingPathComponent("stable.json"))
        let run = URL(fileURLWithPath: settings.statePath).appendingPathComponent("cloudflared/legacy")
        try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: run.appendingPathComponent("config.yml"))
        let legacy = Process(); legacy.executableURL = URL(fileURLWithPath: "/bin/bash")
        legacy.arguments = ["-c", "trap 'exit' TERM; while true; do sleep .03; done", "switchboard-cloudflared", run.appendingPathComponent("config.yml").path]
        try legacy.run()
        defer { if legacy.isRunning { legacy.terminate(); legacy.waitUntilExit() } }
        // Missing preference is an upgrade, not consent inferred from setup.
        try FileManager.default.removeItem(at: initial.experimentalPolicy.file)
        let identity = try XCTUnwrap(OwnedProcess.read(legacy.processIdentifier))
        XCTAssertTrue(OwnedProcess.arguments(identity.pid)?.contains(run.appendingPathComponent("config.yml").path) == true)
        let listed = try FileManager.default.contentsOfDirectory(at: run.deletingLastPathComponent(), includingPropertiesForKeys: [.isDirectoryKey])
        XCTAssertTrue(listed.contains { $0.resolvingSymlinksInPath().path == run.resolvingSymlinksInPath().path })
        XCTAssertTrue(try XCTUnwrap(listed.first).resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true)
        let manager = Manager(settingsURL: initial.settingsURL)
        XCTAssertEqual(manager.settings.statePath, settings.statePath)
        XCTAssertTrue(manager.experimentalPolicy.stopping)
        for _ in 0..<150 {
            if !manager.experimentalPolicy.stopping { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(manager.experimentalFeaturesEnabled)
        XCTAssertTrue(identity.exited)
        for _ in 0..<20 {
            if !legacy.isRunning { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(legacy.isRunning)
        XCTAssertEqual(try Data(contentsOf: sharing.appendingPathComponent("stable.json")), stable)
        XCTAssertNil(manager.sharingSession.urls)
    }

    @MainActor func testExperimentalSettingsRenderInBothThemesAtMinimumWidth() async throws {
        _ = NSApplication.shared
        let (root, manager) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        manager.checkingReleases = true
        manager.releaseLoader = { _ in [] }
        for dark in [false, true] {
            for sharing in [false, true] {
                manager.settingsEditor.pane = sharing ? .sharing : .advanced
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 700),
                    styleMask: [.titled, .closable], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                let host = NSHostingView(rootView: SettingsView(model: manager, appUpdater: AppUpdater(enabled: false))
                    .frame(width: 460, height: 700).environment(\.colorScheme, dark ? .dark : .light))
                window.contentView = host
                host.layoutSubtreeIfNeeded(); window.display()
                try await Task.sleep(for: .milliseconds(100))
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                window.appearance?.performAsCurrentDrawingAppearance { host.cacheDisplay(in: host.bounds, to: bitmap) }
                let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                XCTAssertGreaterThan(png.count, 10_000)
                if let path = ProcessInfo.processInfo.environment["SWITCHBOARD_UI_SNAPSHOT_DIR"] {
                    let folder = URL(fileURLWithPath: path)
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    try png.write(to: folder.appendingPathComponent("experimental-\(sharing ? "sharing" : "advanced")-\(dark ? "dark" : "light").png"))
                }
                window.close()
            }
        }
    }
}
