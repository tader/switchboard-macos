import XCTest
@testable import ManagerKit

final class RuntimeSelectionTests: XCTestCase {
    @MainActor func testRetentionThroughManagerStartupAndRestart() async throws {
        let fm = FileManager.default
        let fixtureVolume = ProcessInfo.processInfo.environment["SWITCHBOARD_CASE_SENSITIVE_FIXTURE_ROOT"].map { URL(fileURLWithPath: $0) }
        let root = (fixtureVolume ?? fm.temporaryDirectory).appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let state = root.appendingPathComponent("state"), data = root.appendingPathComponent("data")
        let file = root.appendingPathComponent("settings.json")
        func directory(_ path: String) throws -> URL {
            let url = root.appendingPathComponent(path)
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }
        func release(_ digit: Character, starts: Bool = true) throws -> URL {
            let revision = String(repeating: digit, count: 40), arch = RuntimeInstaller.arch
            let runtime = try directory("state/releases/\(revision)")
            let node = try directory("state/releases/\(revision)/bin").appendingPathComponent("node")
            let server = starts ? """
            echo '{"event":"started"}'
            while IFS= read -r command; do
              case "$command" in *quit*) exit 0;; esac
            done
            """ : "exit 1"
            try Data("#!/bin/sh\nif [ \"$1\" = --input-type=module ]; then exit 0; fi\n\(server)\n".utf8).write(to: node)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: node.path)
            let manifest = RuntimeManifest(origin: "tader/switchboard", version: "1.0.0",
                revision: revision, protocol: 1, platform: "darwin", arch: arch,
                archive: "switchboard-runtime-darwin-\(arch).tar.gz", sha256: String(repeating: "b", count: 64))
            try RuntimeSelection.atomic(manifest, to: runtime.appendingPathComponent("runtime.json"))
            try Data().write(to: runtime.appendingPathComponent(".prepared"))
            return runtime
        }
        func waitUntil(_ condition: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(10)
            while !condition() {
                if Date() > deadline { throw ManagerError.invalid("Manager transition timed out.") }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        let old = try release("a"), previous = try release("b"), failed = try release("c", starts: false)
        let cancelled = try release("d"), active = try release("e")
        let job = String(repeating: "0", count: 32)
        let oldBackup = try directory("state/backups/\(job)")
        let lookalike = try directory("state/backups/" + String(repeating: "1", count: 32))
        let nativeLookalike = root.appendingPathComponent("state/backups/native-" + UUID().uuidString)
        let unrelated = try directory("state/releases/unrelated")
        let history = try directory("state/history")
        let original = Data("pre-update database".utf8)
        try fm.createDirectory(at: data, withIntermediateDirectories: true)
        let secret = Data("fixture secret key".utf8)
        try secret.write(to: data.appendingPathComponent("secret.key"))
        let plugin = try directory("data/extensions/fixture")
        try Data("plugin state".utf8).write(to: plugin.appendingPathComponent("state.json"))
        try fm.createSymbolicLink(atPath: data.appendingPathComponent("plugin-state").path,
                                  withDestinationPath: "extensions/fixture/state.json")
        for folder in [data, oldBackup, lookalike] {
            try original.write(to: folder.appendingPathComponent("switchboard.db"))
        }
        struct JobRecord: Encodable {
            let job: [String: String]
            let phase = "succeeded"
            let backup: String
        }
        // The previous writer made a verified copy, with no sidecar ownership record.
        let legacySnapshot = root.appendingPathComponent("state/backups/native-" + UUID().uuidString)
        try DataSnapshot.copyVerified(from: data, to: legacySnapshot)
        try fm.copyItem(at: legacySnapshot, to: nativeLookalike)
        try RuntimeSelection.atomic(["job": ["id": job]], to: oldBackup.appendingPathComponent("update-control.json"))
        let formerID = String(repeating: "2", count: 32)
        let formerPath = try directory("state/backups/" + formerID)
        try original.write(to: formerPath.appendingPathComponent("switchboard.db"))
        try RuntimeSelection.atomic(["job": ["id": "different-job"]], to: formerPath.appendingPathComponent("update-control.json"))
        try RuntimeSelection.atomic(JobRecord(job: ["id": formerID], backup: formerPath.path),
                                    to: history.appendingPathComponent(formerID + ".json"))
        let recoveryRuntime = try release("0")
        let recoveryID = String(repeating: "3", count: 32)
        let recoveryBackup = try directory("state/backups/" + recoveryID)
        try RuntimeSelection.atomic(["job": ["id": recoveryID]], to: recoveryBackup.appendingPathComponent("update-control.json"))
        struct RecoveryJob: Encodable {
            let job: [String: String]
            let phase = "recovery-required"
            let previous: String
            let target: String
            let backup: String
        }
        let recoveryFile = history.appendingPathComponent(recoveryID + ".json")
        let recoveryRecord = RecoveryJob(job: ["id": recoveryID], previous: recoveryRuntime.path,
                                          target: recoveryRuntime.path, backup: recoveryBackup.path)
        try RuntimeSelection.atomic(recoveryRecord, to: recoveryFile)
        let sentinel = root.appendingPathComponent("sentinel")
        try Data("external".utf8).write(to: sentinel)
        let staged = try directory("state/.runtime-staging/in-flight")
        try Data("download".utf8).write(to: staged.appendingPathComponent("archive"))
        let loose = state.appendingPathComponent("backups/.loose")
        try Data("12345".utf8).write(to: loose)
        let payload = unrelated.appendingPathComponent("payload")
        try Data("abc".utf8).write(to: payload)
        let externalLink = state.appendingPathComponent("releases/external-link")
        let dangling = state.appendingPathComponent("releases/dangling")
        let alias = state.appendingPathComponent("releases/recovery-alias")
        try fm.createSymbolicLink(atPath: externalLink.path, withDestinationPath: sentinel.path)
        try fm.createSymbolicLink(atPath: unrelated.appendingPathComponent("nested-link").path, withDestinationPath: sentinel.path)
        try fm.createSymbolicLink(atPath: dangling.path, withDestinationPath: "missing")
        try fm.createSymbolicLink(atPath: alias.path, withDestinationPath: recoveryRuntime.lastPathComponent)
        struct AliasRecord: Encodable {
            let job: [String: String]
            let phase: String
            let previous: String
        }
        struct AliasJob: Encodable { let job = ["id": "alias"]; let phase = "recovery-required"; let previous: String; let target: String }
        try RuntimeSelection.atomic(AliasJob(previous: alias.path, target: alias.path), to: history.appendingPathComponent("alias.json"))
        let caseSibling = fixtureVolume == nil ? nil : try directory("state/releases/" + active.lastPathComponent.uppercased())
        let replaced = try directory("state/releases/replaced")
        let cleared = try directory("state/releases/cleared")
        let clearedFile = history.appendingPathComponent("cleared.json")
        try RuntimeSelection.atomic(AliasRecord(job: ["id": "cleared"], phase: "recovery-required", previous: cleared.path), to: clearedFile)
        func fixtureBytes() -> Int {
            [loose, payload].reduce(0) { $0 + ((try? Data(contentsOf: $1).count) ?? 0) }
        }
        let beforeSweep = fixtureBytes()
        let coreJob = JobRecord(job: ["id": job], backup: oldBackup.path)
        try RuntimeSelection.atomic(coreJob, to: history.appendingPathComponent(job + ".json"))
        try RuntimeSelection.atomic(coreJob, to: state.appendingPathComponent("journal.json"))
        let success = state.appendingPathComponent("last-success.json")
        try RuntimeSelection.atomic(["release": previous.path, "previous": old.path, "backup": oldBackup.path], to: success)
        try RuntimeSelection.atomic(["release": previous.path], to: state.appendingPathComponent("current.json"))
        var settings = Settings()
        settings.statePath = state.path; settings.dataPath = data.path; settings.runtimePath = previous.path
        try settings.save(file)
        let manager = Manager(settingsURL: file)
        manager.runtimeTokenReader = { nil }
        let selection = RuntimeRelease(tag: "v1.0.0", prerelease: false, available: true)
        manager.runtimeInstaller = { _ in failed.path }
        manager.installRuntime(selection)
        try await waitUntil { manager.settings.runtimePath == failed.path && !manager.working && !manager.isInstalling }
        XCTAssertTrue(fm.fileExists(atPath: oldBackup.path))
        XCTAssertTrue(fm.fileExists(atPath: previous.path))

        manager.runtimeInstaller = { _ in cancelled.path }
        manager.onChange = { [weak manager] in
            if manager?.phase == "Verifying data and selecting runtime…" { manager?.cancelInstall() }
        }
        manager.installRuntime(selection)
        try await waitUntil { manager.settings.runtimePath == cancelled.path && !manager.isInstalling }
        XCTAssertFalse(manager.isRunning)
        XCTAssertTrue(fm.fileExists(atPath: oldBackup.path))
        manager.onChange = nil

        manager.runtimeInstaller = { _ in active.path }
        manager.installRuntime(selection)
        try await waitUntil { manager.phase == "Running" }
        XCTAssertTrue(fm.fileExists(atPath: oldBackup.path))
        // The real supervisor owns this lease until shutdown. Hold it across the
        // fake child's exit to simulate an interruption before cleanup starts.
        var lease: RuntimeSelection? = RuntimeSelection()
        try lease?.acquire(state.appendingPathComponent("controller-lease.db"))
        manager.stop()
        try await waitUntil { !manager.isRunning && !manager.working }
        lease = nil
        struct CancelledJob: Encodable { let job = ["id": "another-job"]; let phase = "cancelled" }
        try RuntimeSelection.atomic(CancelledJob(), to: state.appendingPathComponent("journal.json"))
        let retention = state.appendingPathComponent("runtime-retention.json")
        let malformed = history.appendingPathComponent("malformed.json")
        let priorSuccess = try Data(contentsOf: success)
        let badRecord: [String: Any] = ["job": ["id": "malformed"], "phase": "recovery-required",
                                        "previous": previous.path, "backup": ["path": oldBackup.path]]
        try JSONSerialization.data(withJSONObject: badRecord).write(to: malformed)
        RuntimeSelection.finishRetention(settings: manager.settings)
        XCTAssertEqual(try Data(contentsOf: success), priorSuccess)
        XCTAssertTrue(fm.fileExists(atPath: retention.path))
        XCTAssertTrue(fm.fileExists(atPath: oldBackup.path))
        let diagnostics = state.appendingPathComponent("runtime-retention-diagnostics.json")
        let detail = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: diagnostics)) as? [String: Any])
        XCTAssertEqual(detail["reason"] as? String, "Could not verify protected recovery paths or updater root identities.")
        XCTAssertTrue((detail["retainedPaths"] as? [String])?.contains(active.path) == true)
        try fm.removeItem(at: malformed)
        RuntimeSelection.finishRetention(settings: manager.settings) { target in
            // Leave a partially removed release that no longer has its marker.
            if target.deletingLastPathComponent().lastPathComponent == "releases" {
                try? fm.removeItem(at: target.appendingPathComponent(".prepared"))
                throw CocoaError(.fileWriteUnknown)
            }
            try fm.removeItem(at: target)
        }
        XCTAssertTrue(fm.fileExists(atPath: retention.path))
        // A job can become recovery-required after a plan was written. Its
        // prepared target is still listed in that plan at restart.
        let lateID = String(repeating: "4", count: 32)
        try RuntimeSelection.atomic(RecoveryJob(job: ["id": lateID], previous: failed.path,
                                               target: failed.path, backup: recoveryBackup.path),
                                    to: history.appendingPathComponent(lateID + ".json"))
        try fm.removeItem(at: replaced)
        try fm.createSymbolicLink(atPath: replaced.path, withDestinationPath: sentinel.path)
        let lateLoose = state.appendingPathComponent("backups/.late-loose")
        try Data("late".utf8).write(to: lateLoose)
        try RuntimeSelection.atomic(AliasRecord(job: ["id": "cleared"], phase: "rolled-back", previous: cleared.path), to: clearedFile)
        let restarted = Manager(settingsURL: file)
        restarted.runtimeTokenReader = { nil }
        restarted.start()
        try await waitUntil { restarted.phase == "Running" }
        restarted.stop()
        try await waitUntil { !restarted.isRunning && !restarted.working }
        XCTAssertFalse(fm.fileExists(atPath: retention.path))
        XCTAssertFalse(fm.fileExists(atPath: diagnostics.path))
        try fm.createDirectory(at: diagnostics, withIntermediateDirectories: false)
        let diagnosticSentinel = diagnostics.appendingPathComponent("owner-data")
        try Data("keep".utf8).write(to: diagnosticSentinel)
        if let caseSibling { XCTAssertFalse(fm.fileExists(atPath: caseSibling.path)) }
        for item in [old, cancelled, oldBackup, formerPath, lookalike, nativeLookalike, legacySnapshot, unrelated, loose, cleared, lateLoose] { XCTAssertFalse(fm.fileExists(atPath: item.path), item.path) }
        for item in [active, previous, failed, recoveryRuntime, recoveryBackup, staged] { XCTAssertTrue(fm.fileExists(atPath: item.path), item.path) }
        let pair = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: success))
        XCTAssertEqual(pair["release"], active.path)
        XCTAssertEqual(pair["previous"], previous.path)
        let remaining = try fm.contentsOfDirectory(atPath: state.appendingPathComponent("backups").path)
        XCTAssertEqual(Set(remaining), Set([recoveryBackup.lastPathComponent,
            URL(fileURLWithPath: try XCTUnwrap(pair["backup"])).lastPathComponent]))
        XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: state.appendingPathComponent("releases").path)),
                       Set([active, previous, failed, recoveryRuntime, alias].map(\.lastPathComponent)))
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: alias.path), recoveryRuntime.lastPathComponent)
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("external".utf8))
        XCTAssertEqual(try Data(contentsOf: staged.appendingPathComponent("archive")), Data("download".utf8))
        XCTAssertEqual(beforeSweep - fixtureBytes(), 8)
        let restored = root.appendingPathComponent("restored")
        try DataSnapshot.copyVerified(from: URL(fileURLWithPath: XCTUnwrap(pair["backup"])), to: restored)
        XCTAssertEqual(try Data(contentsOf: restored.appendingPathComponent("switchboard.db")), original)
        XCTAssertEqual(try Data(contentsOf: restored.appendingPathComponent("secret.key")), secret)
        XCTAssertEqual(try Data(contentsOf: restored.appendingPathComponent("plugin-state")), Data("plugin state".utf8))
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: restored.appendingPathComponent("plugin-state").path),
                       "extensions/fixture/state.json")
        var restoreSettings = settings
        restoreSettings.dataPath = restored.path
        restoreSettings.statePath = try directory("restore-state").path
        restoreSettings.runtimePath = try XCTUnwrap(pair["previous"])
        let restoreFile = root.appendingPathComponent("restore-settings.json")
        try restoreSettings.save(restoreFile)
        let restoredManager = Manager(settingsURL: restoreFile)
        restoredManager.runtimeTokenReader = { nil }
        restoredManager.start()
        try await waitUntil { restoredManager.phase == "Running" }
        restoredManager.stop()
        try await waitUntil { !restoredManager.isRunning && !restoredManager.working }

        // A missing source data folder cannot replace the discoverable pair.
        try fm.moveItem(at: data, to: root.appendingPathComponent("saved-data"))
        let noData = try release("f")
        restarted.runtimeInstaller = { _ in noData.path }
        restarted.installRuntime(selection)
        try await waitUntil { restarted.phase == "Running" }
        restarted.stop()
        try await waitUntil { !restarted.isRunning && !restarted.working }
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: Data(contentsOf: success)), pair)
        XCTAssertTrue(fm.fileExists(atPath: try XCTUnwrap(pair["backup"])))
        XCTAssertTrue(fm.fileExists(atPath: previous.path))

        // Re-select from the known baseline, then replace the new snapshot before
        // the older supervisor releases its lease.
        try fm.moveItem(at: root.appendingPathComponent("saved-data"), to: data.appendingPathComponent("recovered-data"))
        let recoveredData = data.appendingPathComponent("recovered-data")
        try fm.removeItem(at: retention)
        let candidate = try release("c")
        var replacementSettings = restarted.settings
        replacementSettings.dataPath = recoveredData.path
        try replacementSettings.save(file)
        try RuntimeSelection.atomic(["release": active.path], to: state.appendingPathComponent("current.json"))
        let replacementManager = Manager(settingsURL: file)
        replacementManager.runtimeTokenReader = { nil }
        replacementManager.runtimeInstaller = { _ in candidate.path }
        replacementManager.installRuntime(selection)
        try await waitUntil { replacementManager.phase == "Running" }
        let receipt = try JSONDecoder().decode(RuntimeSelection.Retention.self, from: Data(contentsOf: retention))
        let candidateBackup = URL(fileURLWithPath: try XCTUnwrap(receipt.backup))
        try fm.moveItem(at: candidateBackup, to: root.appendingPathComponent("saved-candidate-backup"))
        try fm.createDirectory(at: candidateBackup, withIntermediateDirectories: false)
        replacementManager.stop()
        try await waitUntil { !replacementManager.isRunning && !replacementManager.working }
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: Data(contentsOf: success)), pair)
        XCTAssertTrue(fm.fileExists(atPath: previous.path))

        // An older installer had no pending retention record to explain why the
        // selected release differs from the last confirmed release.
        try fm.removeItem(at: retention)
        let legacyPair = ["release": candidate.path, "previous": noData.path, "backup": recoveryBackup.path]
        try RuntimeSelection.atomic(legacyPair, to: state.appendingPathComponent("current.json"))
        let successor = try release("d")
        replacementManager.runtimeInstaller = { _ in successor.path }
        replacementManager.installRuntime(selection)
        try await waitUntil { replacementManager.phase == "Running" }
        replacementManager.stop()
        try await waitUntil { !replacementManager.isRunning && !replacementManager.working }
        let unresolved = try JSONDecoder().decode(RuntimeSelection.Retention.self, from: Data(contentsOf: retention))
        XCTAssertEqual(unresolved.conflicts?.map(\.release), [candidate.path, active.path])
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: Data(contentsOf: success)), pair)
        for artifact in [noData, candidate, previous, recoveryBackup] {
            XCTAssertTrue(fm.fileExists(atPath: artifact.path), artifact.path)
        }

        // Apply the documented owner procedure. The existing last-success pair
        // is coherent and this fixture has a compatible copy of its active data.
        let recoveryArchive = try directory("owner-recovery-archive")
        let currentFile = state.appendingPathComponent("current.json")
        try fm.copyItem(at: state, to: recoveryArchive.appendingPathComponent("state"))
        try DataSnapshot.copyVerified(from: recoveredData, to: recoveryArchive.appendingPathComponent("data"))
        try RuntimeSelection.atomic(["release": try XCTUnwrap(pair["release"])], to: currentFile)
        try fm.moveItem(at: retention, to: recoveryArchive.appendingPathComponent("runtime-retention.json"))
        let reconciled = Manager(settingsURL: file)
        reconciled.runtimeTokenReader = { nil }
        reconciled.start()
        try await waitUntil { reconciled.phase == "Running" }
        let next = try release("1")
        reconciled.runtimeInstaller = { _ in next.path }
        reconciled.installRuntime(selection)
        try await waitUntil { reconciled.phase == "Running" && reconciled.settings.runtimePath == next.path }
        reconciled.stop()
        try await waitUntil { !reconciled.isRunning && !reconciled.working }
        let reconciledPair = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: success))
        XCTAssertEqual(reconciledPair["release"], next.path)
        XCTAssertEqual(reconciledPair["previous"], active.path)
        XCTAssertEqual(try Data(contentsOf: diagnosticSentinel), Data("keep".utf8))
        XCTAssertFalse(fm.fileExists(atPath: retention.path))
        XCTAssertTrue(fm.fileExists(atPath: recoveryBackup.path))
        XCTAssertTrue(fm.fileExists(atPath: recoveryRuntime.path))
    }
    @MainActor func testFailedNativeRecoveryBlocksSecondInstallAndSurvivesRestart() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        var settings = Settings()
        let state = root.appendingPathComponent("state")
        let failed = state.appendingPathComponent("releases/pending")
        let backup = state.appendingPathComponent("backups/pending")
        let second = state.appendingPathComponent("releases/second")
        for folder in [failed, backup, second] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let marker = backup.appendingPathComponent("snapshot")
        try Data("retain".utf8).write(to: marker)
        settings.statePath = state.path
        settings.dataPath = root.appendingPathComponent("data").path
        let settingsFile = root.appendingPathComponent("settings.json")
        try settings.save(settingsFile)
        let journal = state.appendingPathComponent("runtime-install.json")
        let intent = RuntimeSelection.Retention(release: failed.path, previous: nil, backup: backup.path)
        try RuntimeSelection.atomic(RuntimeSelection.Pending(runtime: failed.path, settings: settings, retention: intent), to: journal)
        let original = try Data(contentsOf: journal)

        let manager = Manager(settingsURL: settingsFile)
        XCTAssertNotNil(manager.error)
        manager.runtimeInstaller = { _ in second.path }
        manager.installRuntime(RuntimeRelease(tag: "v1.0.0", prerelease: false, available: true))
        let deadline = Date().addingTimeInterval(5)
        while manager.isInstalling && Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(manager.isInstalling)
        XCTAssertTrue(manager.error?.contains("existing native installation journal") == true)
        XCTAssertNotNil(Manager(settingsURL: settingsFile).error)
        XCTAssertEqual(try Data(contentsOf: journal), original)
        XCTAssertTrue(fm.fileExists(atPath: failed.path))
        XCTAssertEqual(try Data(contentsOf: marker), Data("retain".utf8))
    }

    func testSweepDoesNotOpenLinkedRoots() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let state = root.appendingPathComponent("state")
        let external = root.appendingPathComponent("external")
        try fm.createDirectory(at: state, withIntermediateDirectories: true)
        try fm.createDirectory(at: external, withIntermediateDirectories: true)
        let sentinel = external.appendingPathComponent("sentinel")
        try Data("untouched".utf8).write(to: sentinel)
        try fm.createSymbolicLink(at: state.appendingPathComponent("releases"), withDestinationURL: external)
        let handle = try RuntimeSweep(path: state.path)
        XCTAssertThrowsError(try RuntimeSweep(path: "releases", parent: handle))
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("untouched".utf8))
    }

    func testReleaseCatalogueFiltersDraftsAndMarksMissingAssets() throws {
        let bytes = Data("""
        [{"draft":false,"tag_name":"v1.0.0-beta.1","prerelease":true,"assets":[]},
         {"draft":true,"tag_name":"v2.0.0","assets":[]},
         {"draft":false,"tag_name":"unsafe/tag","assets":[]},
         {"draft":false,"tag_name":"v1.0.0","prerelease":false,"assets":[{"name":"runtime-darwin-\(RuntimeInstaller.arch).json"},{"name":"switchboard-runtime-darwin-\(RuntimeInstaller.arch).tar.gz"}]}]
        """.utf8)
        let releases = try ReleaseCatalog.parse(bytes)
        XCTAssertEqual(releases.count, 2)
        XCTAssertTrue(releases[0].prerelease); XCTAssertFalse(releases[0].available)
        XCTAssertEqual(releases[1].version, "1.0.0"); XCTAssertTrue(releases[1].available)
        XCTAssertThrowsError(try ReleaseCatalog.parse(Data("{}".utf8)))
    }
    func testLeaseConflictDoesNotAllowConcurrentSelection() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = RuntimeSelection(), second = RuntimeSelection()
        try first.acquire(root.appendingPathComponent("lease.db"))
        try withExtendedLifetime(first) { XCTAssertThrowsError(try second.acquire(root.appendingPathComponent("lease.db"))) }
    }
    func testInterruptedCommitSynchronizesBothPointers() throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let state = root.appendingPathComponent("state"), runtime = state.appendingPathComponent("releases/new")
        try fm.createDirectory(at: runtime, withIntermediateDirectories: true)
        let manifest = RuntimeManifest(origin: "tader/switchboard", version: "1.0.0", revision: String(repeating: "a", count: 40), protocol: 1, platform: "darwin", arch: RuntimeInstaller.arch, archive: "switchboard-runtime-darwin-\(RuntimeInstaller.arch).tar.gz", sha256: String(repeating: "b", count: 64))
        try JSONEncoder().encode(manifest).write(to: runtime.appendingPathComponent("runtime.json"))
        var settings = Settings(); settings.statePath = state.path; settings.dataPath = root.appendingPathComponent("data").path
        var next = settings; next.runtimePath = runtime.path; next.configured = true
        let file = root.appendingPathComponent("settings.json")
        try RuntimeSelection.atomic(RuntimeSelection.Pending(runtime: runtime.path, settings: next), to: state.appendingPathComponent("runtime-install.json"))
        try RuntimeSelection.recover(settingsURL: file, settings: &settings)
        XCTAssertEqual(try Settings.load(file).runtimePath, runtime.path)
        let current = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: state.appendingPathComponent("current.json")))
        XCTAssertEqual(current["release"], runtime.path)
        XCTAssertFalse(fm.fileExists(atPath: state.appendingPathComponent("runtime-install.json").path))
    }
    func testInterruptedDowngradeCannotCommitWhileLivePreviewsNeedRetirement() throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let state = root.appendingPathComponent("state")
        let older = state.appendingPathComponent("releases/older")
        let capable = state.appendingPathComponent("releases/capable")
        try fm.createDirectory(at: older, withIntermediateDirectories: true)
        try fm.createDirectory(at: capable, withIntermediateDirectories: true)
        let manifest = RuntimeManifest(origin: "tader/switchboard", version: "1.0.0", revision: String(repeating: "a", count: 40), protocol: 1, platform: "darwin", arch: RuntimeInstaller.arch, archive: "switchboard-runtime-darwin-\(RuntimeInstaller.arch).tar.gz", sha256: String(repeating: "b", count: 64))
        try JSONEncoder().encode(manifest).write(to: older.appendingPathComponent("runtime.json"))
        try RuntimeSelection.atomic(["release": capable.path], to: state.appendingPathComponent("current.json"))
        try RuntimeSelection.atomic(["stores": [["retired": false]]], to: state.appendingPathComponent("activity-preview-control.json"))
        var settings = Settings(); settings.statePath = state.path; settings.dataPath = root.appendingPathComponent("data").path
        settings.runtimePath = capable.path
        var next = settings; next.runtimePath = older.path; next.configured = true
        let journal = state.appendingPathComponent("runtime-install.json")
        try RuntimeSelection.atomic(RuntimeSelection.Pending(runtime: older.path, settings: next), to: journal)
        XCTAssertThrowsError(try RuntimeSelection.recover(settingsURL: root.appendingPathComponent("settings.json"), settings: &settings))
        XCTAssertEqual(try RuntimeSelection.selectedRuntime(settings), capable.path)
        XCTAssertTrue(fm.fileExists(atPath: journal.path))
    }

    func testArchitectureMismatchExplainsRepair() throws {
        let other = RuntimeInstaller.arch == "arm64" ? "x64" : "arm64"
        let m = RuntimeManifest(origin: "tader/switchboard", version: "1.0.0", revision: String(repeating: "a", count: 40), protocol: 1, platform: "darwin", arch: other, archive: "switchboard-runtime-darwin-\(other).tar.gz", sha256: String(repeating: "b", count: 64))
        XCTAssertThrowsError(try m.validate(version: m.version, revision: m.revision, arch: RuntimeInstaller.arch)) { error in
            XCTAssertTrue(error.localizedDescription.contains("Reinstall"))
            XCTAssertTrue(error.localizedDescription.contains(other))
        }
    }
}
