import Foundation
import OSLog
import SQLite3

/// Coordinates native installs with the server's existing SQLite ownership leases.
final class RuntimeSelection {
    private var leases: [OpaquePointer] = []
    deinit { for lease in leases { sqlite3_close(lease) } }
    func acquire(_ path: URL) throws {
        var db: OpaquePointer?
        guard sqlite3_open(path.path, &db) == SQLITE_OK, let db else { if let db { sqlite3_close(db) }; throw ManagerError.invalid("Cannot open installation lease.") }
        guard sqlite3_exec(db, "PRAGMA busy_timeout=0; CREATE TABLE IF NOT EXISTS lease(id INTEGER); BEGIN EXCLUSIVE;", nil, nil, nil) == SQLITE_OK else { sqlite3_close(db); throw ManagerError.invalid("Another server or updater owns these folders. Stop it before installing.") }
        leases.append(db)
    }
    static func atomic<T: Encodable>(_ value: T, to file: URL) throws {
        try JSONEncoder().encode(value).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let handle = try FileHandle(forWritingTo: file); defer { try? handle.close() }; try handle.synchronize()
        let fd = open(file.deletingLastPathComponent().path, O_RDONLY); if fd >= 0 { defer { close(fd) }; _ = fsync(fd) }
    }
    struct Retention: Codable {
        let release: String
        let previous: String?
        let backup: String?
        var coreJob: String?
        var snapshot: SnapshotReceipt?
        var baseline: RollbackRecord?
        var conflicts: [RollbackRecord]?
        var started = false
        var plan: [Artifact]?
    }
    struct RollbackRecord: Codable, Equatable {
        let release: String
        let previous: String?
        let backup: String?
        let jobId: String?
    }
    struct SnapshotReceipt: Codable, Equatable {
        let inode: String
        let digest: String
    }
    struct Artifact: Codable {
        let path: String
        let inode: String
    }
    struct Pending: Codable {
        let runtime: String
        let settings: Settings
        var retention: Retention?
    }

    private static let log = Logger(subsystem: "Switchboard", category: "RuntimeRetention")
    private static let terminal = ["succeeded", "rolled-back", "failed", "cancelled"]
    private static let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]

    private static func read<T: Decodable>(_ type: T.Type, at url: URL) throws -> T? {
        do { return try JSONDecoder().decode(type, from: Data(contentsOf: url)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    private static func retentionFile(_ state: URL) -> URL {
        state.appendingPathComponent("runtime-retention.json")
    }

    private static func realDirectory(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: keys) else { return false }
        return values.isDirectory == true && values.isSymbolicLink != true
    }

    private static func regularFile(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: keys) else { return false }
        return values.isRegularFile == true && values.isSymbolicLink != true
    }

    private static func inode(_ url: URL) throws -> String {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let number = attributes[.systemFileNumber] as? NSNumber else {
            throw ManagerError.invalid("Could not identify updater artifact.")
        }
        return String(number.uint64Value)
    }

    private static func ownershipFile(_ state: URL, _ backup: URL) -> URL {
        state.appendingPathComponent("snapshot-ownership").appendingPathComponent(backup.lastPathComponent + ".json")
    }

    private static func recordSnapshot(_ backup: URL, in state: URL) throws -> SnapshotReceipt {
        let marker = ownershipFile(state, backup)
        let folder = marker.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard realDirectory(folder) else { throw ManagerError.invalid("Invalid snapshot ownership folder.") }
        let receipt = try SnapshotReceipt(inode: inode(backup), digest: DataSnapshot.retentionDigest(backup))
        try atomic(receipt, to: marker)
        return receipt
    }

    private struct ArtifactIdentity: Decodable {
        let inode: String
        init(from decoder: Decoder) throws {
            enum Key: CodingKey { case inode }
            let values = try decoder.container(keyedBy: Key.self)
            if let text = try? values.decode(String.self, forKey: .inode) { inode = text }
            else { inode = String(try values.decode(UInt64.self, forKey: .inode)) }
        }
    }

    private struct CoreJob: Decodable {
        struct Job: Decodable { let id: String }
        let job: Job?
        let phase: String
        let previous: String?
        let target: String?
        let backup: String?
    }

    private struct SnapshotControl: Decodable { let job: CoreJob.Job? }

    private static func ownedBackup(_ child: URL, state: URL) -> Bool {
        let name = child.lastPathComponent
        if name.hasPrefix("native-"), UUID(uuidString: String(name.dropFirst(7))) != nil {
            let marker = ownershipFile(state, child)
            guard realDirectory(marker.deletingLastPathComponent()),
                  regularFile(marker), let record = try? read(ArtifactIdentity.self, at: marker),
                  let identity = try? inode(child) else { return false }
            return record.inode == identity
        }
        let historyFile = state.appendingPathComponent("history/\(name).json")
        let control = child.appendingPathComponent("update-control.json")
        guard name.range(of: "^[a-f0-9]{32}$", options: .regularExpression) != nil,
              realDirectory(state.appendingPathComponent("history")),
              regularFile(historyFile), let history = try? read(CoreJob.self, at: historyFile),
              let backup = history.backup, regularFile(control),
              let snapshot = try? read(SnapshotControl.self, at: control),
              snapshot.job?.id == name else { return false }
        return history.job?.id == name && terminal.contains(history.phase)
            && (try? Settings.canonical(backup)) == (try? Settings.canonical(child.path))
    }

    private static func ownedRelease(_ child: URL) -> Bool {
        let metadata = child.appendingPathComponent("runtime.json")
        guard regularFile(child.appendingPathComponent(".prepared")), regularFile(metadata),
              let manifest = try? read(RuntimeManifest.self, at: metadata),
              (try? manifest.validate(version: manifest.version, revision: manifest.revision,
                                      arch: manifest.arch)) != nil else { return false }
        let name = child.lastPathComponent
        let prefix = "\(manifest.revision)-\(manifest.arch)-"
        return name == manifest.revision
            || (name.hasPrefix(prefix) && UUID(uuidString: String(name.dropFirst(prefix.count))) != nil)
    }

    private static func pathKeys(_ path: String) -> [String] {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        return [url.path, url.resolvingSymlinksInPath().path].map {
            $0.precomposedStringWithCanonicalMapping.lowercased()
        }
    }

    private static func isKept(_ url: URL, by paths: [String]) -> Bool {
        pathKeys(url.path).contains { key in
            paths.contains { $0 == key || $0.hasPrefix(key + "/") }
        }
    }

    private static func keptPaths(_ retention: Retention, state: URL) throws -> [String] {
        var paths = [retention.release, retention.previous, retention.backup].compactMap { $0 }
        let history = state.appendingPathComponent("history")
        let entries: [URL]
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: history.path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory else {
                throw ManagerError.invalid("Invalid updater history directory.")
            }
            entries = try FileManager.default.contentsOfDirectory(at: history, includingPropertiesForKeys: Array(keys))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return paths.flatMap(pathKeys)
        }
        for entry in entries where entry.lastPathComponent.range(
            of: "^[a-zA-Z0-9_-]{1,100}[.]json$", options: .regularExpression) != nil {
            guard regularFile(entry), let record = try read(CoreJob.self, at: entry),
                  record.job?.id == entry.deletingPathExtension().lastPathComponent else {
                throw ManagerError.invalid("Invalid updater history record.")
            }
            if !terminal.contains(record.phase) {
                paths.append(contentsOf: [record.previous, record.target, record.backup].compactMap { $0 })
            }
        }
        return paths.flatMap(pathKeys)
    }

    private static func discover(_ state: URL, retention: Retention) throws -> [Artifact] {
        let kept = try keptPaths(retention, state: state)
        var plan: [Artifact] = []
        for name in ["backups", "releases"] {
            let root = state.appendingPathComponent(name)
            guard realDirectory(root) else { continue }
            for child in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys)) {
                guard realDirectory(child), !isKept(child, by: kept),
                      name == "backups" ? ownedBackup(child, state: state) : ownedRelease(child) else { continue }
                plan.append(Artifact(path: name + "/" + child.lastPathComponent, inode: try inode(child)))
            }
        }
        return plan
    }

    static func confirmStartup(settings: Settings, runtime: String) {
        let state = URL(fileURLWithPath: settings.statePath)
        let file = retentionFile(state)
        do {
            guard var retention = try read(Retention.self, at: file),
                  retention.release == runtime, !retention.started,
                  try selectedRuntime(settings) == runtime else { return }
            // The running child holds the controller lease. Only record readiness here.
            retention.started = true
            try atomic(retention, to: file)
        } catch {
            log.error("Could not record updater startup: \(error.localizedDescription, privacy: .private)")
        }
    }

    static func finishRetention(settings: Settings, remove: (URL) throws -> Void = FileManager.default.removeItem(at:)) {
        let state = URL(fileURLWithPath: settings.statePath)
        let file = retentionFile(state)
        let fm = FileManager.default
        guard fm.fileExists(atPath: file.path) else { return }
        do {
            let ownership = RuntimeSelection()
            try ownership.acquire(state.appendingPathComponent("controller-lease.db"))
            defer { withExtendedLifetime(ownership) {} }
            guard !fm.fileExists(atPath: state.appendingPathComponent("runtime-install.json").path),
                  var retention = try read(Retention.self, at: file), retention.started,
                  retention.conflicts?.isEmpty ?? true,
                  try selectedRuntime(settings) == retention.release,
                  let previous = retention.previous, let backup = retention.backup, let snapshot = retention.snapshot,
                  realDirectory(URL(fileURLWithPath: retention.release)),
                  realDirectory(URL(fileURLWithPath: previous)), realDirectory(URL(fileURLWithPath: backup)),
                  realDirectory(URL(fileURLWithPath: settings.dataPath)) else { return }
            try ownership.acquire(URL(fileURLWithPath: settings.dataPath).appendingPathComponent(".server-lease.db"))
            let journal = state.appendingPathComponent("journal.json")
            let record = try read(CoreJob.self, at: journal)
            guard record.map({ terminal.contains($0.phase) }) ?? true,
                  record?.phase != "succeeded" || record?.job?.id == retention.coreJob else { return }

            let backupURL = URL(fileURLWithPath: backup)
            let successFile = state.appendingPathComponent("last-success.json")
            let observed = try read(RollbackRecord.self, at: successFile)
            let replacement = RollbackRecord(release: retention.release, previous: previous, backup: backup,
                                             jobId: backupURL.lastPathComponent)
            guard observed == retention.baseline || observed == replacement,
                  realDirectory(state.appendingPathComponent("backups")),
                  backupURL.deletingLastPathComponent().resolvingSymlinksInPath().path
                    == state.appendingPathComponent("backups").resolvingSymlinksInPath().path,
                  ownedBackup(backupURL, state: state),
                  try read(SnapshotReceipt.self, at: ownershipFile(state, backupURL)) == snapshot,
                  try inode(backupURL) == snapshot.inode,
                  try DataSnapshot.retentionDigest(backupURL) == snapshot.digest else { return }
            let kept = try keptPaths(retention, state: state)
            if observed != replacement { try atomic(replacement, to: successFile) }
            if retention.plan == nil {
                retention.plan = try discover(state, retention: retention)
                try atomic(retention, to: file)
            }
            for artifact in retention.plan ?? [] {
                let parts = artifact.path.split(separator: "/", omittingEmptySubsequences: false)
                guard parts.count == 2, ["backups", "releases"].contains(parts[0]),
                      !["", ".", ".."].contains(parts[1]) else { continue }
                let target = state.appendingPathComponent(artifact.path)
                guard realDirectory(target.deletingLastPathComponent()), realDirectory(target),
                      !isKept(target, by: kept), try inode(target) == artifact.inode,
                      parts[0] != "backups" || ownedBackup(target, state: state) else { continue }
                if parts[0] == "backups", parts[1].range(of: "^[a-f0-9]{32}$", options: .regularExpression) != nil {
                    // Keep the embedded proof until the snapshot payload is gone.
                    for child in try fm.contentsOfDirectory(at: target, includingPropertiesForKeys: nil)
                    where child.lastPathComponent != "update-control.json" {
                        try remove(child)
                    }
                }
                try remove(target)
                let marker = ownershipFile(state, target)
                if parts[0] == "backups", realDirectory(marker.deletingLastPathComponent()) {
                    try? fm.removeItem(at: marker)
                }
            }
            try fm.removeItem(at: file)
        } catch {
            log.error("Could not finish updater retention: \(error.localizedDescription, privacy: .private)")
        }
    }
    static func selectedRuntime(_ settings: Settings) throws -> String? {
        let current = URL(fileURLWithPath: settings.statePath).appendingPathComponent("current.json")
        guard FileManager.default.fileExists(atPath: current.path) else { return settings.runtimePath }
        guard let selected = try read(RollbackRecord.self, at: current)?.release else {
            throw ManagerError.invalid("The selected runtime metadata needs repair.")
        }
        return selected
    }
    static func supportsPreviews(_ runtime: String) throws -> Bool {
        let build = URL(fileURLWithPath: runtime).appendingPathComponent("build-info.json")
        guard FileManager.default.fileExists(atPath: build.path) else { return false }
        let info = try JSONSerialization.jsonObject(with: Data(contentsOf: build)) as? [String: Any]
        return info?["activityPreviewStore"] as? Int == 1
    }
    static func retirePreviews(_ settings: Settings, destinations: [String] = []) throws {
        struct Binding: Decodable { let retired: Bool? }
        struct Control: Decodable { let stores: [Binding] }
        let control = URL(fileURLWithPath: settings.statePath).appendingPathComponent("activity-preview-control.json")
        guard FileManager.default.fileExists(atPath: control.path) else { return }
        let bindings = try JSONDecoder().decode(Control.self, from: Data(contentsOf: control)).stores
        guard bindings.contains(where: { $0.retired != true }) else { return }
        guard let runtime = try selectedRuntime(settings), try supportsPreviews(runtime) else {
            throw ManagerError.invalid("Preview storage needs recovery with a compatible runtime before changing this installation.")
        }
        let directory = URL(fileURLWithPath: runtime)
        let process = Process()
        process.executableURL = directory.appendingPathComponent("bin/node")
        process.currentDirectoryURL = directory
        process.environment = ["PATH": "/usr/bin:/bin"]
        process.arguments = ["updater/retire-desktop-previews.ts", settings.dataPath, settings.statePath, runtime] + destinations
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw ManagerError.invalid("Could not retire the existing preview store. Check the storage and retry.")
        }
    }
    static func recover(settingsURL: URL, settings: inout Settings, ownLease: Bool = true) throws {
        let state = URL(fileURLWithPath: settings.statePath), journal = state.appendingPathComponent("runtime-install.json")
        guard FileManager.default.fileExists(atPath: journal.path) else { return }
        let ownership = RuntimeSelection()
        if ownLease {
            try ownership.acquire(state.appendingPathComponent("controller-lease.db"))
            let data = URL(fileURLWithPath: settings.dataPath)
            if FileManager.default.fileExists(atPath: data.path) { try ownership.acquire(data.appendingPathComponent(".server-lease.db")) }
        }
        defer { withExtendedLifetime(ownership) {} }
        let pending = try JSONDecoder().decode(Pending.self, from: Data(contentsOf: journal))
        let manifest = try JSONDecoder().decode(RuntimeManifest.self, from: Data(contentsOf: URL(fileURLWithPath: pending.runtime).appendingPathComponent("runtime.json")))
        try manifest.validate(version: manifest.version, revision: manifest.revision, arch: RuntimeInstaller.arch)
        if try !supportsPreviews(pending.runtime) { try retirePreviews(settings) }
        try atomic(["release": pending.runtime], to: state.appendingPathComponent("current.json"))
        try pending.settings.save(settingsURL); settings = pending.settings
        if let retention = pending.retention { try atomic(retention, to: retentionFile(state)) }
        try FileManager.default.removeItem(at: journal)
    }
    /// The SQLite leases are authoritative; lock-file PIDs can be stale or reused.
    /// Explicit recovery archives only advisory metadata and never signals a PID.
    func recoverServerLock(settings: Settings) throws -> Bool {
        try settings.validate()
        let fm = FileManager.default
        let state = URL(fileURLWithPath: settings.statePath), data = URL(fileURLWithPath: settings.dataPath)
        guard fm.fileExists(atPath: data.path) else { return false }
        try fm.createDirectory(at: state, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try acquire(state.appendingPathComponent("controller-lease.db"))
        try acquire(data.appendingPathComponent(".server-lease.db"))
        let lock = data.appendingPathComponent(".server-lock")
        guard fm.fileExists(atPath: lock.path) else { return false }
        let attributes = try lock.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard attributes.isRegularFile == true, attributes.isSymbolicLink != true else { throw ManagerError.invalid("The server lock is not a regular metadata file. Inspect it before recovery.") }
        let archive = state.appendingPathComponent("recovered-locks")
        try fm.createDirectory(at: archive, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: archive.path)
        // Preserve the original bytes, including malformed or foreign-host metadata.
        // Do not remove or replace either SQLite lease database.
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: lock.path)
        try fm.moveItem(at: lock, to: archive.appendingPathComponent(UUID().uuidString + ".server-lock"))
        return true
    }
    func select(runtime: String, settings: Settings, settingsURL: URL) throws -> Settings {
        let fm = FileManager.default, state = URL(fileURLWithPath: settings.statePath), data = URL(fileURLWithPath: settings.dataPath)
        try acquire(state.appendingPathComponent("controller-lease.db"))
        let coreJournal = state.appendingPathComponent("journal.json")
        let coreRecord = try Self.read(CoreJob.self, at: coreJournal)
        if let coreRecord, !Self.terminal.contains(coreRecord.phase) {
            throw ManagerError.invalid("Resolve the existing updater recovery journal before selecting a runtime. The downloaded runtime is retained.")
        }
        // Reinstall can repair a broken pointer. Keep its artifacts if we cannot
        // identify the previous runtime with confidence.
        let previous = try? Self.selectedRuntime(settings)
        let earlier = try Self.read(Retention.self, at: Self.retentionFile(state))
        let confirmed = try Self.read(RollbackRecord.self, at: state.appendingPathComponent("last-success.json"))
        let selection = try? Self.read(RollbackRecord.self, at: state.appendingPathComponent("current.json"))
        var backupPath: String?
        var snapshot: SnapshotReceipt?
        if fm.fileExists(atPath: data.path) {
            try acquire(data.appendingPathComponent(".server-lease.db"))
            let lock = data.appendingPathComponent(".server-lock")
            if fm.fileExists(atPath: lock.path) {
                let record = try JSONSerialization.jsonObject(with: Data(contentsOf: lock)) as? [String: Any]
                guard let pid = record?["pid"] as? Int32, pid > 1, record?["host"] as? String == ProcessInfo.processInfo.hostName,
                      kill(pid, 0) == -1, errno == ESRCH else { throw ManagerError.invalid("A server lock remains. Choose Recover Server Lock in Settings, then retry installation.") }
                try fm.removeItem(at: lock)
            }
            let control = data.appendingPathComponent("update-control.json")
            if fm.fileExists(atPath: control.path) {
                let object = try JSONSerialization.jsonObject(with: Data(contentsOf: control)) as? [String: Any]
                if let job = object?["job"] as? [String: Any], let phase = job["state"] as? String,
                   !["succeeded", "rolled-back", "failed", "cancelled"].contains(phase) { throw ManagerError.invalid("An existing updater job needs cancellation or recovery before selecting a runtime.") }
            }
            let backup = state.appendingPathComponent("backups/native-" + UUID().uuidString)
            try fm.createDirectory(at: backup.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try DataSnapshot.copyVerified(from: data, to: backup)
            snapshot = try Self.recordSnapshot(backup, in: state)
            backupPath = backup.path
            let rehearsal = state.appendingPathComponent("rehearsal-" + UUID().uuidString)
            defer { try? fm.removeItem(at: rehearsal) }
            try fm.createDirectory(at: rehearsal, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            // Copy the database and WAL together while holding the server ownership lease.
            let database = fm.fileExists(atPath: backup.appendingPathComponent("switchboard.db").path) ? "switchboard.db" : "hub.db"
            for suffix in ["", "-wal", "-shm"] {
                let source = backup.appendingPathComponent(database + suffix)
                if fm.fileExists(atPath: source.path) { try fm.copyItem(at: source, to: rehearsal.appendingPathComponent(database + suffix)) }
            }
            let process = Process(); process.executableURL = URL(fileURLWithPath: runtime).appendingPathComponent("bin/node")
            process.currentDirectoryURL = URL(fileURLWithPath: runtime)
            process.environment = ["PATH": "/usr/bin:/bin", "SWITCHBOARD_DATA_DIR": rehearsal.path, "NODE_ENV": "production"]
            process.arguments = ["--input-type=module", "-e", "const m=await import('./server/db.ts');m.initDb();m.db.close()"]
            process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
            try process.run()
            let deadline = Date().addingTimeInterval(90)
            while process.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
            if process.isRunning { process.terminate(); Thread.sleep(forTimeInterval: 0.1); if process.isRunning { kill(process.processIdentifier, SIGKILL) }; process.waitUntilExit(); throw ManagerError.invalid("Database compatibility check timed out. Your data is preserved.") }
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw ManagerError.invalid("This version cannot open a copy of your database. Choose a compatible newer release. Your data and backup are preserved.") }
        }
        var next = settings; next.runtimePath = runtime; next.configured = true
        // A selection that never started cannot become the next rollback runtime.
        let unconfirmed = earlier?.release == previous && earlier?.started == false
        var conflicts = earlier?.conflicts ?? []
        if !unconfirmed, let confirmed, let selection, selection.release != confirmed.release {
            conflicts.append(contentsOf: [selection, confirmed])
        } else if let confirmed, let selection,
                  (selection.previous != nil && selection.previous != confirmed.previous)
                    || (selection.backup != nil && selection.backup != confirmed.backup) {
            conflicts.append(contentsOf: [selection, confirmed])
        }
        var retention = Retention(release: runtime,
            previous: unconfirmed ? earlier?.previous : previous,
            backup: backupPath == nil ? nil : (unconfirmed ? earlier?.backup : backupPath),
            coreJob: coreRecord?.job?.id,
            snapshot: snapshot == nil ? nil : (unconfirmed ? earlier?.snapshot : snapshot),
            baseline: confirmed,
            conflicts: conflicts.isEmpty ? nil : conflicts)
        if conflicts.isEmpty, retention.previous != nil, retention.backup != nil {
            retention.plan = try? Self.discover(state, retention: retention)
        }
        try Self.atomic(Pending(runtime: runtime, settings: next, retention: retention), to: state.appendingPathComponent("runtime-install.json"))
        var recovered = settings; try Self.recover(settingsURL: settingsURL, settings: &recovered, ownLease: false)
        return recovered
    }
}
