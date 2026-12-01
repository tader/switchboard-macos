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
        var sweepVersion: Int?
        var sweepRoots: [String: String]?
        var sweep: [Artifact]?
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
        let identity: String
        let rootIdentity: String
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
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else {
                throw ManagerError.invalid("Invalid updater metadata file.")
            }
            return try JSONDecoder().decode(type, from: Data(contentsOf: url))
        }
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

    private struct CoreJob: Decodable {
        struct Job: Decodable { let id: String }
        let job: Job?
        let phase: String
        let previous: String?
        let target: String?
        let backup: String?

        private enum Key: CodingKey { case job, phase, previous, target, backup }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: Key.self)
            job = try values.decodeIfPresent(Job.self, forKey: .job)
            let phase = try values.decode(String.self, forKey: .phase)
            self.phase = phase
            func reference(_ key: Key) throws -> String? {
                if RuntimeSelection.terminal.contains(phase) {
                    return try values.decodeIfPresent(String.self, forKey: key)
                }
                return values.contains(key) ? try values.decode(String.self, forKey: key) : nil
            }
            previous = try reference(.previous)
            target = try reference(.target)
            backup = try reference(.backup)
        }
    }

    private static func pathKey(_ path: String) -> String {
        path.precomposedStringWithCanonicalMapping
    }

    private static func pathKeys(_ path: String) -> [String] {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        var keys = [url.path, url.resolvingSymlinksInPath().path]
        var pending = Array(url.pathComponents.dropFirst())
        var parent = URL(fileURLWithPath: "/")
        var hops = 0
        while !pending.isEmpty, hops < 40 {
            let member = pending.removeFirst()
            if member == "." { continue }
            if member == ".." { parent.deleteLastPathComponent(); continue }
            let next = parent.appendingPathComponent(member)
            if let link = try? FileManager.default.destinationOfSymbolicLink(atPath: next.path) {
                keys.append(next.path)
                if link.hasPrefix("/") { parent = URL(fileURLWithPath: "/") }
                pending = link.split(separator: "/").map(String.init) + pending
                hops += 1
            } else {
                parent = next
            }
        }
        return keys.map(pathKey)
    }

    private static func isKept(_ url: URL, by paths: [String], caseSensitive: Bool) -> Bool {
        let key = pathKey(url.standardizedFileURL.path)
        let canonicalParent = url.deletingLastPathComponent().resolvingSymlinksInPath()
        let canonicalKey = pathKey(canonicalParent.appendingPathComponent(url.lastPathComponent).path)
        func fold(_ value: String) -> String { caseSensitive ? value : value.lowercased() }
        let keys = [key, canonicalKey].map(fold)
        return paths.map(fold).contains { path in
            keys.contains { path == $0 || path.hasPrefix($0 + "/") }
        }
    }

    private static func keptPaths(_ retention: Retention, state: URL) throws -> [String] {
        var paths = [retention.release, retention.previous, retention.backup].compactMap { $0 }
        if let current = try read(RollbackRecord.self, at: state.appendingPathComponent("current.json")) {
            paths.append(contentsOf: [current.release, current.previous, current.backup].compactMap { $0 })
        }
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
                let references = [record.previous, record.target, record.backup].compactMap { $0 }
                guard record.previous != nil, references.allSatisfy({ $0.hasPrefix("/") && !$0.contains("\0") }) else {
                    throw ManagerError.invalid("Invalid unresolved updater reference.")
                }
                paths.append(contentsOf: references)
            }
        }
        return paths.flatMap(pathKeys)
    }

    private static func sweepRoot(_ name: String, in state: RuntimeSweep) throws -> RuntimeSweep? {
        do { return try RuntimeSweep(path: name, parent: state) }
        catch RuntimeSweep.Failure.system(ENOENT) { return nil }
        catch RuntimeSweep.Failure.system(ENOTDIR), RuntimeSweep.Failure.system(ELOOP), RuntimeSweep.Failure.unsafe {
            log.error("Skipping an unsafe updater sweep root.")
            return nil
        }
    }

    private static func captureRoots(_ state: RuntimeSweep) throws -> [String: String] {
        var roots: [String: String] = [:]
        for name in ["backups", "releases"] {
            if let info = try state.entry(name), info.st_mode & S_IFMT == S_IFDIR {
                roots[name] = RuntimeSweep.identity(info)
            }
        }
        return roots
    }

    private static func discover(_ state: URL, pinned: RuntimeSweep, roots: [String: String],
                                 kept: [String]) -> (plan: [Artifact], deferred: Set<String>) {
        var plan: [Artifact] = []
        var deferred: Set<String> = []
        for name in ["backups", "releases"] {
            do {
                guard let identity = roots[name], let root = try sweepRoot(name, in: pinned) else { continue }
                guard RuntimeSweep.identity(root.info) == identity else {
                    log.error("Skipping a substituted updater sweep root.")
                    continue
                }
                let caseSensitive = try root.caseSensitive()
                let entries: [Artifact] = try root.names().compactMap { child in
                    let relative = name + "/" + child
                    guard !isKept(state.appendingPathComponent(relative), by: kept, caseSensitive: caseSensitive),
                          let info = try root.entry(child) else { return nil }
                    return Artifact(path: relative, identity: RuntimeSweep.identity(info), rootIdentity: identity)
                }
                plan.append(contentsOf: entries)
            } catch {
                deferred.insert(name)
                log.error("Could not enumerate an updater sweep root. Cleanup will retry.")
            }
        }
        return (plan, deferred)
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

    private struct RetentionDiagnostic: Encodable {
        let reason: String
        let retainedPaths: [String]
        let recordedAt: Date
    }

    static func finishRetention(settings: Settings, remove: ((URL) throws -> Void)? = nil) {
        let state = URL(fileURLWithPath: settings.statePath)
        let file = retentionFile(state)
        let fm = FileManager.default
        guard state.path != "/", fm.fileExists(atPath: file.path) else { return }
        do {
            let pinned = try RuntimeSweep(path: state.path)
            let ownership = RuntimeSelection()
            try ownership.acquire(state.appendingPathComponent("controller-lease.db"))
            defer { withExtendedLifetime(ownership) {} }
            let diagnostics = state.appendingPathComponent("runtime-retention-diagnostics.json")
            var reason: String? = "Could not read the native cleanup intent."
            var retained: [String] = []
            defer {
                if let reason {
                    try? atomic(RetentionDiagnostic(reason: reason, retainedPaths: Array(Set(retained)).sorted(), recordedAt: Date()), to: diagnostics)
                    log.notice("Runtime cleanup deferred: \(reason, privacy: .public)")
                } else if let entry = try? pinned.entry(diagnostics.lastPathComponent),
                          entry.st_mode & S_IFMT == S_IFREG {
                    // The pinned state directory contains other owner data.
                    _ = unlinkat(pinned.fd, diagnostics.lastPathComponent, 0)
                }
            }
            guard var retention = try read(Retention.self, at: file) else { return }
            retained = [retention.release, retention.previous, retention.backup].compactMap { $0 }
            retained += (retention.conflicts ?? []).flatMap { record in
                [record.release, record.previous, record.backup].compactMap { $0 }
            }
            reason = "A native installation still needs recovery."
            guard !fm.fileExists(atPath: state.appendingPathComponent("runtime-install.json").path) else { return }
            reason = "The selected runtime has not confirmed startup."
            guard retention.started else { return }
            reason = "The cleanup intent uses an unsupported version."
            guard retention.sweepVersion == nil || [2, 3].contains(retention.sweepVersion ?? 0) else { return }
            reason = "Runtime or rollback records disagree."
            guard retention.conflicts?.isEmpty ?? true,
                  let current = try read(RollbackRecord.self, at: state.appendingPathComponent("current.json")),
                  current.release == retention.release else { return }
            reason = "The rollback runtime, snapshot, or data folder is unavailable."
            guard let previous = retention.previous, let backup = retention.backup, let snapshot = retention.snapshot,
                  realDirectory(URL(fileURLWithPath: retention.release)),
                  realDirectory(URL(fileURLWithPath: previous)), realDirectory(URL(fileURLWithPath: backup)),
                  realDirectory(URL(fileURLWithPath: settings.dataPath)) else { return }
            reason = "Could not acquire the data ownership lease."
            try ownership.acquire(URL(fileURLWithPath: settings.dataPath).appendingPathComponent(".server-lease.db"))
            reason = "The API update journal requires recovery or records a newer success."
            let journal = state.appendingPathComponent("journal.json")
            let record = try read(CoreJob.self, at: journal)
            if let record, !terminal.contains(record.phase) {
                retained += [record.previous, record.target, record.backup].compactMap { $0 }
            }
            guard record.map({ terminal.contains($0.phase) }) ?? true,
                  record?.phase != "succeeded" || record?.job?.id == retention.coreJob else { return }

            reason = "Runtime or rollback records disagree."
            guard try current.previous.map({ try Settings.canonical($0) == Settings.canonical(previous) }) ?? true,
                  try current.backup.map({ try Settings.canonical($0) == Settings.canonical(backup) }) ?? true else { return }
            let backupURL = URL(fileURLWithPath: backup)
            let successFile = state.appendingPathComponent("last-success.json")
            let observed = try read(RollbackRecord.self, at: successFile)
            let replacement = RollbackRecord(release: retention.release, previous: previous, backup: backup,
                                             jobId: backupURL.lastPathComponent)
            if let observed { retained += [observed.release, observed.previous, observed.backup].compactMap { $0 } }
            guard observed == retention.baseline || observed == replacement else { return }
            reason = "The rollback snapshot failed verification."
            guard realDirectory(state.appendingPathComponent("backups")),
                  backupURL.deletingLastPathComponent().resolvingSymlinksInPath().path
                    == state.appendingPathComponent("backups").resolvingSymlinksInPath().path,
                  realDirectory(ownershipFile(state, backupURL).deletingLastPathComponent()),
                  regularFile(ownershipFile(state, backupURL)),
                  try read(SnapshotReceipt.self, at: ownershipFile(state, backupURL)) == snapshot,
                  try inode(backupURL) == snapshot.inode,
                  try DataSnapshot.retentionDigest(backupURL) == snapshot.digest else { return }
            reason = "Could not verify protected recovery paths or updater root identities."
            let kept = try keptPaths(retention, state: state)
            retained += kept
            // Version 2 only recorded roots that had planned children.
            var roots = retention.sweepRoots ?? [:]
            if retention.sweepVersion == 2 {
                for entry in retention.sweep ?? [] {
                    guard let part = entry.path.split(separator: "/").first else { continue }
                    let root = String(part)
                    guard roots[root] == nil || roots[root] == entry.rootIdentity else {
                        throw ManagerError.invalid("Conflicting updater sweep roots.")
                    }
                    roots[root] = entry.rootIdentity
                }
            }
            guard !roots.isEmpty else { return }
            retention.sweepVersion = 3
            retention.sweepRoots = roots
            reason = "Could not finish the updater sweep."
            let inventory = discover(state, pinned: pinned, roots: roots, kept: kept)
            let deferred = (retention.sweep ?? []).filter {
                inventory.deferred.contains(String($0.path.prefix { $0 != "/" }))
            }
            retention.sweep = inventory.plan + deferred
            try atomic(retention, to: file)
            if observed != replacement { try atomic(replacement, to: successFile) }
            var unfinished = deferred
            for artifact in inventory.plan {
                let parts = artifact.path.split(separator: "/", omittingEmptySubsequences: false)
                guard parts.count == 2, ["backups", "releases"].contains(parts[0]),
                      !parts[1].contains("\0"), !["", ".", ".."].contains(parts[1]) else { continue }
                let target = state.appendingPathComponent(artifact.path)
                do {
                    guard let root = try sweepRoot(String(parts[0]), in: pinned) else { continue }
                    guard RuntimeSweep.identity(root.info) == artifact.rootIdentity else {
                        log.error("Skipping a substituted updater sweep root.")
                        continue
                    }
                    guard try !isKept(target, by: kept, caseSensitive: root.caseSensitive()),
                          let info = try root.entry(String(parts[1])) else { continue }
                    let identity = RuntimeSweep.identity(info)
                    guard identity == artifact.identity else {
                        // Persist the new identity before any subsequent removal.
                        unfinished.append(Artifact(path: artifact.path, identity: identity,
                                                   rootIdentity: artifact.rootIdentity))
                        continue
                    }
                    if let remove { try remove(target) }
                    else { try root.remove(String(parts[1]), expecting: artifact.identity) }
                } catch {
                    unfinished.append(artifact)
                    log.error("An updater artifact could not be removed.")
                }
            }
            if !unfinished.isEmpty || !inventory.deferred.isEmpty {
                let directories = inventory.deferred.sorted()
                reason = directories.isEmpty ? "Some updater entries could not be removed."
                    : "Could not enumerate updater directories: " + directories.joined(separator: ", ")
                retained += directories.map { state.appendingPathComponent($0).path }
                retained += unfinished.map { state.appendingPathComponent($0.path).path }
                retention.sweep = unfinished
                try atomic(retention, to: file)
                return
            }
            try fm.removeItem(at: file)
            reason = nil
        } catch {
            log.error("Could not finish updater retention: \(error.localizedDescription, privacy: .private)")
        }
    }
    static func selectedRuntime(_ settings: Settings) throws -> String? {
        let state = URL(fileURLWithPath: settings.statePath)
        if let current = try read(RollbackRecord.self, at: state.appendingPathComponent("current.json")) {
            return current.release
        }
        // The API updater can advance the confirmed runtime without changing
        // native Settings. A missing pointer must not select stale Settings.
        if let confirmed = try read(RollbackRecord.self, at: state.appendingPathComponent("last-success.json")) {
            let release = URL(fileURLWithPath: confirmed.release)
            let manifest = try read(RuntimeManifest.self, at: release.appendingPathComponent("runtime.json"))
            guard confirmed.release.hasPrefix("/"), let manifest,
                  FileManager.default.isExecutableFile(atPath: release.appendingPathComponent("bin/node").path) else {
                throw ManagerError.invalid("The confirmed runtime needs recovery before selection.")
            }
            try manifest.validate(version: manifest.version, revision: manifest.revision, arch: RuntimeInstaller.arch)
            return confirmed.release
        }
        return settings.runtimePath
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
        let pinned = try RuntimeSweep(path: state.path)
        guard try pinned.entry("runtime-install.json") == nil else {
            throw ManagerError.invalid("Resolve the existing native installation journal before selecting another runtime.")
        }
        let coreJournal = state.appendingPathComponent("journal.json")
        let coreRecord = try Self.read(CoreJob.self, at: coreJournal)
        if let coreRecord, !Self.terminal.contains(coreRecord.phase) {
            throw ManagerError.invalid("Resolve the existing updater recovery journal before selecting a runtime. The downloaded runtime is retained.")
        }
        // Reinstall can repair a broken pointer. Keep its artifacts if we cannot
        // identify the previous runtime with confidence.
        let previous = try Self.selectedRuntime(settings)
        let earlier = try Self.read(Retention.self, at: Self.retentionFile(state))
        let confirmed = try Self.read(RollbackRecord.self, at: state.appendingPathComponent("last-success.json"))
        let selection = try? Self.read(RollbackRecord.self, at: state.appendingPathComponent("current.json"))
        if selection == nil, let earlier, earlier.release != previous {
            throw ManagerError.invalid("Reconcile the missing runtime pointer with the existing Settings update before installing.")
        }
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
        let runtime = try RuntimeInstaller.publish(runtime, state: state)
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
            retention.sweepVersion = 3
            retention.sweepRoots = try Self.captureRoots(pinned)
        }
        try Self.atomic(Pending(runtime: runtime, settings: next, retention: retention), to: state.appendingPathComponent("runtime-install.json"))
        var recovered = settings; try Self.recover(settingsURL: settingsURL, settings: &recovered, ownLease: false)
        return recovered
    }
}
