import XCTest
@testable import ManagerKit

final class RuntimeSelectionTests: XCTestCase {
    func testRetentionRunsOnlyAfterSuccessfulSelectionAndPreservesRollback() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let state = root.appendingPathComponent("state")
        let data = root.appendingPathComponent("data")
        let file = root.appendingPathComponent("settings.json")
        let backups = state.appendingPathComponent("backups")
        let releases = state.appendingPathComponent("releases")
        try fm.createDirectory(at: data, withIntermediateDirectories: true)
        let original = Data("original data".utf8)
        try original.write(to: data.appendingPathComponent("switchboard.db"))
        func directory(_ parent: URL, _ name: String) throws -> URL {
            let url = parent.appendingPathComponent(name)
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }
        func release(_ digit: Character, fresh: Bool = false, result: Int = 0) throws -> URL {
            let revision = String(repeating: digit, count: 40)
            let arch = RuntimeInstaller.arch
            let runtime = try directory(releases, fresh ? "\(revision)-\(arch)-\(UUID())" : revision)
            let node = try directory(runtime, "bin").appendingPathComponent("node")
            try Data("#!/bin/sh\nexit \(result)\n".utf8).write(to: node)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: node.path)
            let manifest = RuntimeManifest(origin: "tader/switchboard", version: "1.0.0",
                revision: revision, protocol: 1, platform: "darwin", arch: arch,
                archive: "switchboard-runtime-darwin-\(arch).tar.gz", sha256: String(repeating: "b", count: 64))
            try JSONEncoder().encode(manifest).write(to: runtime.appendingPathComponent("runtime.json"))
            try Data().write(to: runtime.appendingPathComponent(".prepared"))
            return runtime
        }
        let oldRelease = try release("a")
        let oldReinstall = try release("b", fresh: true)
        let previous = try release("c", fresh: true)
        let failed = try release("d", fresh: true, result: 1)
        let active = try release("e", fresh: true)
        let oldNative = try directory(backups, "native-\(UUID())")
        let oldCore = try directory(backups, String(repeating: "0", count: 32))
        try original.write(to: oldCore.appendingPathComponent("hub.db"))
        let unrelatedBackup = try directory(backups, "manual-export")
        let unrelatedID = try directory(backups, String(repeating: "1", count: 32))
        let unrelatedRelease = try directory(releases, String(repeating: "f", count: 40))
        let symlink = backups.appendingPathComponent("native-\(UUID())")
        try fm.createSymbolicLink(at: symlink, withDestinationURL: unrelatedBackup)
        var settings = Settings()
        settings.statePath = state.path
        settings.dataPath = data.path
        settings.runtimePath = previous.path
        try RuntimeSelection.atomic(["release": previous.path], to: state.appendingPathComponent("current.json"))

        XCTAssertThrowsError(try RuntimeSelection().select(runtime: failed.path, settings: settings, settingsURL: file))
        XCTAssertEqual(try RuntimeSelection.selectedRuntime(settings), previous.path)
        for artifact in [oldRelease, oldReinstall, oldNative, oldCore, failed, previous] {
            XCTAssertTrue(fm.fileExists(atPath: artifact.path), artifact.lastPathComponent)
        }
        let failedSnapshots = try fm.contentsOfDirectory(atPath: backups.path).filter {
            $0.hasPrefix("native-") && $0 != oldNative.lastPathComponent && $0 != symlink.lastPathComponent
        }
        XCTAssertEqual(failedSnapshots.count, 1)

        settings = try RuntimeSelection().select(runtime: active.path, settings: settings, settingsURL: file)
        XCTAssertEqual(try RuntimeSelection.selectedRuntime(settings), active.path)
        for artifact in [oldRelease, oldReinstall, oldNative, oldCore, failed] {
            XCTAssertFalse(fm.fileExists(atPath: artifact.path), artifact.lastPathComponent)
        }
        for artifact in [previous, active, unrelatedBackup, unrelatedID, unrelatedRelease, symlink] {
            XCTAssertTrue(fm.fileExists(atPath: artifact.path), artifact.lastPathComponent)
        }
        let retained = try fm.contentsOfDirectory(atPath: backups.path).filter {
            $0.hasPrefix("native-") && $0 != symlink.lastPathComponent
        }
        let snapshot = try XCTUnwrap(retained.first)
        XCTAssertEqual(retained.count, 1)
        XCTAssertFalse(failedSnapshots.contains(snapshot))
        XCTAssertEqual(try Data(contentsOf: backups.appendingPathComponent(snapshot + "/switchboard.db")), original)
        XCTAssertEqual(try Data(contentsOf: data.appendingPathComponent("switchboard.db")), original)

        // Replay the final recovery step with the same committed retention pair.
        let pending = RuntimeSelection.Pending(runtime: active.path, settings: settings,
            retention: .init(previous: previous.path, backup: snapshot))
        try RuntimeSelection.atomic(pending, to: state.appendingPathComponent("runtime-install.json"))
        let beforeReplay = try fm.contentsOfDirectory(atPath: backups.path).sorted()
        try RuntimeSelection.recover(settingsURL: file, settings: &settings)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: backups.path).sorted(), beforeReplay)
        XCTAssertTrue(fm.fileExists(atPath: previous.path))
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
