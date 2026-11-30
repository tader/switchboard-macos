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
        let previous: String?
        let backup: String?
    }
    struct Pending: Codable {
        let runtime: String
        let settings: Settings
        var retention: Retention?
    }

    private static func prune(state: URL, active: String, retention: Retention) {
        let fm = FileManager.default
        let log = Logger(subsystem: "Switchboard", category: "RuntimeRetention")
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        let keptReleases = [active, retention.previous].compactMap { $0 }.map {
            URL(fileURLWithPath: $0).resolvingSymlinksInPath().standardizedFileURL.path
        }
        func pruneDirectory(_ name: String, obsolete: (URL) -> Bool) {
            let root = state.appendingPathComponent(name)
            do {
                let attributes = try root.resourceValues(forKeys: keys)
                guard attributes.isDirectory == true, attributes.isSymbolicLink != true else { return }
                for child in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys)) {
                    do {
                        let attributes = try child.resourceValues(forKeys: keys)
                        if attributes.isDirectory == true, attributes.isSymbolicLink != true, obsolete(child) {
                            try fm.removeItem(at: child)
                        }
                    } catch {
                        log.error("Could not prune an obsolete updater artifact: \(error.localizedDescription, privacy: .private)")
                    }
                }
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                // There are no artifacts in this category yet.
            } catch {
                log.error("Could not enumerate updater artifacts: \(error.localizedDescription, privacy: .private)")
            }
        }
        pruneDirectory("backups") { child in
            let name = child.lastPathComponent
            guard name != retention.backup else { return false }
            if name.hasPrefix("native-"), UUID(uuidString: String(name.dropFirst(7))) != nil { return true }
            // The older core updater used bare job IDs for automatic snapshots.
            guard name.range(of: "^[a-f0-9]{32}$", options: .regularExpression) != nil else { return false }
            return ["switchboard.db", "hub.db"].contains { database in
                guard let attributes = try? child.appendingPathComponent(database).resourceValues(forKeys: keys) else { return false }
                return attributes.isRegularFile == true && attributes.isSymbolicLink != true
            }
        }
        pruneDirectory("releases") { child in
            let path = child.resolvingSymlinksInPath().standardizedFileURL.path
            guard !keptReleases.contains(where: { $0 == path || $0.hasPrefix(path + "/") }),
                  let marker = try? child.appendingPathComponent(".prepared").resourceValues(forKeys: keys),
                  marker.isRegularFile == true, marker.isSymbolicLink != true,
                  let metadata = try? child.appendingPathComponent("runtime.json").resourceValues(forKeys: keys),
                  metadata.isRegularFile == true, metadata.isSymbolicLink != true,
                  let bytes = try? Data(contentsOf: child.appendingPathComponent("runtime.json")),
                  let manifest = try? JSONDecoder().decode(RuntimeManifest.self, from: bytes),
                  (try? manifest.validate(version: manifest.version, revision: manifest.revision,
                                          arch: manifest.arch)) != nil else { return false }
            let name = child.lastPathComponent
            let prefix = "\(manifest.revision)-\(manifest.arch)-"
            return name == manifest.revision
                || (name.hasPrefix(prefix) && UUID(uuidString: String(name.dropFirst(prefix.count))) != nil)
        }
    }
    static func selectedRuntime(_ settings: Settings) throws -> String? {
        let current = URL(fileURLWithPath: settings.statePath).appendingPathComponent("current.json")
        guard FileManager.default.fileExists(atPath: current.path) else { return settings.runtimePath }
        guard let selected = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: current))["release"] else {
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
        try FileManager.default.removeItem(at: journal)
        if let retention = pending.retention {
            prune(state: state, active: pending.runtime, retention: retention)
        }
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
        if fm.fileExists(atPath: coreJournal.path) {
            let j = try JSONSerialization.jsonObject(with: Data(contentsOf: coreJournal)) as? [String: Any]
            guard let phase = j?["phase"] as? String, ["succeeded", "rolled-back", "failed", "cancelled"].contains(phase) else { throw ManagerError.invalid("Resolve the existing updater recovery journal before selecting a runtime. The downloaded runtime is retained.") }
        }
        // Reinstall can repair a broken pointer. Keep its artifacts if we cannot
        // identify the previous runtime with confidence.
        let previous = Result { try Self.selectedRuntime(settings) }
        var backupName: String?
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
            backupName = backup.lastPathComponent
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
        let retention = try? previous.map { Retention(previous: $0, backup: backupName) }.get()
        try Self.atomic(Pending(runtime: runtime, settings: next, retention: retention), to: state.appendingPathComponent("runtime-install.json"))
        var recovered = settings; try Self.recover(settingsURL: settingsURL, settings: &recovered, ownLease: false)
        return recovered
    }
}
