import XCTest
@testable import ManagerKit

final class DesktopUpdateTests: XCTestCase {
    @MainActor func testPackagedRepairStartsWithoutManualStartAndKeepsRetention() async throws {
        guard let directory = ProcessInfo.processInfo.environment["SWITCHBOARD_TEST_FIXED_RUNTIME_ASSETS"] else {
            throw XCTSkip("Set SWITCHBOARD_TEST_FIXED_RUNTIME_ASSETS to exercise packaged runtime repair")
        }
        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let assets = URL(fileURLWithPath: directory)
        let manifest = try JSONDecoder().decode(RuntimeManifest.self, from: Data(contentsOf: assets.appendingPathComponent("runtime-darwin-\(RuntimeInstaller.arch).json")))
        let archive = try Data(contentsOf: assets.appendingPathComponent(manifest.archive))
        let state = root.appendingPathComponent("state"), data = root.appendingPathComponent("data")
        let fixedRuntime = try RuntimeInstaller.extract(archive: archive, manifest: manifest, statePath: state.path)
        guard try RuntimeSelection.supportsPreviews(fixedRuntime) else { return XCTFail("The repair fixture must support preview storage.") }
        let affectedRuntime: String?
        if let directory = ProcessInfo.processInfo.environment["SWITCHBOARD_TEST_AFFECTED_RUNTIME_ASSETS"] {
            let old = URL(fileURLWithPath: directory)
            let metadata = try Data(contentsOf: old.appendingPathComponent("runtime-darwin-\(RuntimeInstaller.arch).json"))
            let affected = try JSONDecoder().decode(RuntimeManifest.self, from: metadata)
            XCTAssertEqual(affected.version, "0.17.0")
            affectedRuntime = try RuntimeInstaller.extract(archive: Data(contentsOf: old.appendingPathComponent(affected.archive)), manifest: affected, statePath: state.path)
        } else {
            affectedRuntime = nil
        }
        // Existing v0.17-style installation: retained data/policy, no preview binding.
        try fm.createDirectory(at: data, withIntermediateDirectories: true)
        let fixtureBytes = 32 * 1024 * 1024
        try Data(repeating: 65, count: fixtureBytes).write(to: data.appendingPathComponent("payload-fixture"))
        let seed = Process(); seed.executableURL = URL(fileURLWithPath: affectedRuntime ?? fixedRuntime).appendingPathComponent("bin/node")
        seed.currentDirectoryURL = URL(fileURLWithPath: affectedRuntime ?? fixedRuntime)
        seed.environment = ["PATH": "/usr/bin:/bin", "SWITCHBOARD_DATA_DIR": data.path]
        seed.arguments = ["--input-type=module", "-e", "const d=await import('./server/db.ts');d.initDb();const c=await import('./server/crypto.ts');c.initKey();const u=await import('./server/users.ts');const owner=u.createUser('synthetic-owner','admin');d.run('UPDATE users SET password_hash = ? WHERE id = ?',c.hashPassword('synthetic-test-password'),owner.id);const session=u.createSession(owner.id);(await import('./server/activity-output.ts')).setOutputRetention(9);(await import('node:fs')).writeFileSync(process.argv[1],session);d.db.close()", root.appendingPathComponent("session").path]
        seed.standardOutput = FileHandle.nullDevice; seed.standardError = FileHandle.nullDevice
        try seed.run(); seed.waitUntilExit(); XCTAssertEqual(seed.terminationStatus, 0)
        let session = try String(contentsOf: root.appendingPathComponent("session"), encoding: .utf8)
        var settings = Settings(); settings.dataPath = data.path; settings.statePath = state.path
        settings.runtimePath = affectedRuntime ?? fixedRuntime; settings.configured = true; settings.port = Int.random(in: 20000...50000)
        settings.browserURL = "http://127.0.0.1:\(settings.port)"
        let previousRuntime = try XCTUnwrap(settings.runtimePath)
        if affectedRuntime == nil {
            // Simulate API A → B with stale native Settings (A) and a lost current pointer.
            let stale = try RuntimeInstaller.extract(archive: archive, manifest: manifest,
                statePath: state.path, fresh: true)
            settings.runtimePath = stale
            try RuntimeSelection.atomic(["release": fixedRuntime, "previous": stale],
                                        to: state.appendingPathComponent("last-success.json"))
            XCTAssertFalse(fm.fileExists(atPath: state.appendingPathComponent("current.json").path))
        }
        let file = root.appendingPathComponent("settings.json"); try settings.save(file)
        let concurrentDownload = try RuntimeInstaller.extract(archive: archive, manifest: manifest,
            statePath: state.path, fresh: true, stageOnly: true)
        defer { RuntimeInstaller.discardStaging(concurrentDownload, state: state.path) }
        XCTAssertTrue(concurrentDownload.contains("/.runtime-staging/"))
        let transfer = URL(fileURLWithPath: concurrentDownload).deletingLastPathComponent()
            .appendingPathComponent("transfer.partial")
        try Data().write(to: transfer)
        let writer = Task.detached {
            let stream = try FileHandle(forWritingTo: transfer)
            defer { try? stream.close() }
            while !Task.isCancelled {
                try stream.write(contentsOf: Data([42]))
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        defer { writer.cancel() }
        let obsolete = state.appendingPathComponent("backups/.fixture-obsolete")
        try fm.createDirectory(at: obsolete.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("obsolete".utf8).write(to: obsolete)
        let manager = Manager(settingsURL: file)
        manager.runtimeInstaller = { state in try RuntimeInstaller.extract(archive: archive, manifest: manifest, statePath: state, fresh: true, stageOnly: true) }
        func waitForReady(_ manager: Manager) async throws {
            let deadline = Date().addingTimeInterval(60)
            while !manager.canOpenBrowser {
                if let error = manager.error { throw ManagerError.invalid(error) }
                if Date() > deadline { throw ManagerError.invalid("The selected runtime did not start.") }
                try await Task.sleep(for: .milliseconds(100))
            }
            XCTAssertTrue(manager.isRunning)
            let (_, ready) = try await URLSession.shared.data(from: URL(string: settings.browserURL + "/readyz")!)
            XCTAssertEqual((ready as? HTTPURLResponse)?.statusCode, 200)
        }
        func checkPolicy(reason: String) async throws {
            var request = URLRequest(url: URL(string: settings.browserURL + "/api/admin/activity-retention")!)
            request.setValue("switchboard_session=" + session, forHTTPHeaderField: "Cookie")
            let (bytes, response) = try await URLSession.shared.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            let policy = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            XCTAssertEqual(policy["hours"] as? Int, 9)
            let capture = try XCTUnwrap(policy["capture"] as? [String: Any])
            XCTAssertEqual(capture["available"] as? Bool, reason == "ready")
            XCTAssertEqual(capture["reason"] as? String, reason)
        }
        do {
            if affectedRuntime != nil {
                manager.start()
                try await waitForReady(manager)
                try await checkPolicy(reason: "restore-unsupported")
            }
            manager.installRuntime(RuntimeRelease(tag: "v" + manifest.version, prerelease: false, available: true))
            // The old runtime may still be ready while the manager stops it for installation.
            let deadline = Date().addingTimeInterval(60)
            while !manager.canOpenBrowser || manager.settings.runtimePath == previousRuntime {
                if let error = manager.error { throw ManagerError.invalid(error) }
                if Date() > deadline { throw ManagerError.invalid("Repair did not start the selected runtime automatically.") }
                try await Task.sleep(for: .milliseconds(100))
            }
            try await waitForReady(manager)
            try await checkPolicy(reason: "ready")
            let runtime = try XCTUnwrap(manager.settings.runtimePath)
            if fm.fileExists(atPath: runtime + "/updater/native-sweep.node") {
                let deadline = Date().addingTimeInterval(10)
                while fm.fileExists(atPath: state.appendingPathComponent("runtime-retention.json").path) {
                    if Date() > deadline { throw ManagerError.invalid("Live packaged cleanup did not finish.") }
                    try await Task.sleep(for: .milliseconds(100))
                }
                XCTAssertFalse(fm.fileExists(atPath: obsolete.path))
                XCTAssertTrue(manager.isRunning)
                try await checkPolicy(reason: "ready")
            }
        } catch {
            manager.stop()
            while manager.isRunning || manager.working { try await Task.sleep(for: .milliseconds(100)) }
            throw error
        }
        func stopManager() async throws {
            manager.stop()
            let deadline = Date().addingTimeInterval(15)
            while manager.isRunning || manager.working {
                if Date() > deadline { throw ManagerError.invalid("Owned server did not stop.") }
                try await Task.sleep(for: .milliseconds(100))
            }
        }

        let runtime = try XCTUnwrap(manager.settings.runtimePath)
        if fm.fileExists(atPath: runtime + "/updater/native-sweep.node") {
            try await stopManager()
        } else {
            // The old supervisor leaves finalization to Swift. Deny directory
            // reads after selection pins the root, while allowing traversal.
            let releases = state.appendingPathComponent("releases")
            let intent = state.appendingPathComponent("runtime-retention.json")
            func pending() throws -> RuntimeSelection.Retention {
                try JSONDecoder().decode(RuntimeSelection.Retention.self, from: Data(contentsOf: intent))
            }
            let rootIdentity = try XCTUnwrap(pending().sweepRoots?["releases"])
            // The existing fixture's obsolete file lives in backups. Put an
            // additional obsolete entry in the temporarily unreadable root.
            let blocked = releases.appendingPathComponent("blocked-obsolete")
            try Data("obsolete".utf8).write(to: blocked)
            try fm.setAttributes([.posixPermissions: 0o100], ofItemAtPath: releases.path)
            defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: releases.path) }
            XCTAssertThrowsError(try fm.contentsOfDirectory(atPath: releases.path))
            try await stopManager()
            let confirmed = state.appendingPathComponent("last-success.json")
            let published = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: confirmed))
            XCTAssertEqual(published["previous"], previousRuntime)
            XCTAssertEqual(published["release"], runtime)
            XCTAssertTrue(fm.fileExists(atPath: try XCTUnwrap(published["backup"])))
            XCTAssertTrue(fm.fileExists(atPath: blocked.path))
            XCTAssertEqual(try pending().sweepRoots?["releases"], rootIdentity)
            manager.start()
            do {
                try await waitForReady(manager)
                try await checkPolicy(reason: "ready")
                XCTAssertEqual(try pending().sweepRoots?["releases"], rootIdentity)
            } catch {
                try await stopManager()
                throw error
            }
            try await stopManager()
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: releases.path)
            manager.start()
            do {
                try await waitForReady(manager)
                try await checkPolicy(reason: "ready")
                XCTAssertFalse(fm.fileExists(atPath: blocked.path))
                XCTAssertFalse(fm.fileExists(atPath: intent.path))
            } catch {
                try await stopManager()
                throw error
            }
            try await stopManager()
        }

        XCTAssertFalse(fm.fileExists(atPath: obsolete.path))
        XCTAssertTrue(fm.isExecutableFile(atPath: concurrentDownload + "/bin/node"))
        XCTAssertGreaterThan(try Data(contentsOf: transfer).count, 0)
        XCTAssertTrue(try XCTUnwrap(manager.settings.runtimePath).hasPrefix(state.appendingPathComponent("releases").path + "/"))
        let success = state.appendingPathComponent("last-success.json")
        var pair = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: success))
        XCTAssertEqual(pair["previous"], previousRuntime)
        func measure(_ cycle: Int, _ phase: String) throws -> (releaseBytes: Int, backupBytes: Int) {
            func inventory(_ name: String, paths: [String?]) throws -> Int {
                let folder = state.appendingPathComponent(name)
                let entries = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                XCTAssertEqual(Set(entries.map(\.lastPathComponent)), Set(paths.compactMap { $0 }.map {
                    URL(fileURLWithPath: $0).lastPathComponent
                }))
                let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
                var bytes = 0
                let iterator = try XCTUnwrap(fm.enumerator(at: folder, includingPropertiesForKeys: Array(keys)))
                for case let file as URL in iterator {
                    let info = try file.resourceValues(forKeys: keys)
                    if info.isSymbolicLink == true { iterator.skipDescendants() }
                    else if info.isRegularFile == true { bytes += info.fileSize ?? 0 }
                }
                print("Settings upgrade \(cycle) \(phase) \(name): \(entries.count) entries, \(bytes) logical bytes")
                XCTAssertGreaterThan(bytes, 0)
                return bytes
            }
            return try (inventory("releases", paths: [pair["release"], pair["previous"]]),
                        inventory("backups", paths: [pair["backup"]]))
        }
        func bootRollback(_ pair: [String: String], label: String, expectedPolicy: String) async throws {
            XCTAssertEqual(pair["release"], manager.settings.runtimePath)
            let snapshot = URL(fileURLWithPath: try XCTUnwrap(pair["backup"]))
            let restored = root.appendingPathComponent("restored-data-" + label)
            try DataSnapshot.copyVerified(from: snapshot, to: restored)
            XCTAssertEqual(try DataSnapshot.retentionDigest(restored), try DataSnapshot.retentionDigest(snapshot))
            XCTAssertEqual(try Data(contentsOf: restored.appendingPathComponent("payload-fixture")).count, fixtureBytes)
            var rollback = settings
            rollback.runtimePath = try XCTUnwrap(pair["previous"])
            rollback.dataPath = restored.path
            rollback.statePath = root.appendingPathComponent("restored-state-" + label).path
            let rollbackFile = root.appendingPathComponent("restored-settings-" + label + ".json")
            try rollback.save(rollbackFile)
            let rollbackManager = Manager(settingsURL: rollbackFile)
            rollbackManager.start()
            do {
                try await waitForReady(rollbackManager)
                // The original session and saved policy prove the restored server can
                // open the database and use the complete snapshot.
                try await checkPolicy(reason: expectedPolicy)
            } catch {
                rollbackManager.stop()
                while rollbackManager.isRunning || rollbackManager.working { try await Task.sleep(for: .milliseconds(100)) }
                throw error
            }
            rollbackManager.stop()
            let rollbackStopDeadline = Date().addingTimeInterval(15)
            while rollbackManager.isRunning || rollbackManager.working {
                if Date() > rollbackStopDeadline { return XCTFail("Restored server did not stop") }
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        _ = try measure(1, "shutdown")
        try await bootRollback(pair, label: "first", expectedPolicy: affectedRuntime == nil ? "ready" : "restore-unsupported")
        var secondMeasurement: (releaseBytes: Int, backupBytes: Int)?
        for cycle in 2...3 {
            let previous = try XCTUnwrap(manager.settings.runtimePath)
            manager.installRuntime(RuntimeRelease(tag: "v" + manifest.version, prerelease: false, available: true))
            do {
                try await waitForReady(manager)
                try await checkPolicy(reason: "ready")
                if let active = manager.settings.runtimePath,
                   fm.fileExists(atPath: active + "/updater/native-sweep.node") {
                    let intent = state.appendingPathComponent("runtime-retention.json")
                    let deadline = Date().addingTimeInterval(10)
                    while fm.fileExists(atPath: intent.path) {
                        if Date() > deadline { throw ManagerError.invalid("Live packaged cleanup did not finish.") }
                        try await Task.sleep(for: .milliseconds(100))
                    }
                    pair = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: success))
                    _ = try measure(cycle, "ready")
                    try await Task.sleep(for: .milliseconds(250))
                    _ = try measure(cycle, "idle")
                }
                try await stopManager()
                pair = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: success))
                XCTAssertEqual(pair["previous"], previous)
                XCTAssertNotEqual(pair["release"], previous)
                let measured = try measure(cycle, "shutdown")
                XCTAssertGreaterThanOrEqual(measured.backupBytes, fixtureBytes)
                if let secondMeasurement {
                    XCTAssertEqual(measured.releaseBytes, secondMeasurement.releaseBytes)
                    XCTAssertLessThan(abs(measured.backupBytes - secondMeasurement.backupBytes), 1024 * 1024)
                } else { secondMeasurement = measured }
                manager.start()
                try await waitForReady(manager)
                try await checkPolicy(reason: "ready")
                _ = try measure(cycle, "restart")
                try await stopManager()
            } catch {
                try await stopManager()
                throw error
            }
        }
        try await bootRollback(pair, label: "final", expectedPolicy: "ready")
    }
}
