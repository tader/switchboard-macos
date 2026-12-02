import Combine
import Darwin
import Foundation

/// Durable consent is separate from editable server settings. An interrupted
/// session revokes consent even if a later opt-out write was lost.
@MainActor final class ExperimentalPolicy: ObservableObject {
    struct Record: Codable {
        var enabled = false
        var sessionOpen = false
        var automaticEligible = false
        var shutdownPending = false
        var ingressInstance: String?
        var ingressOwner: OwnedProcess?
        var ingressUnresolved = false
        var launches: [String] = []
    }
    @Published private(set) var enabled = false
    @Published private(set) var savingFailed = false
    @Published private(set) var stopping = false
    @Published private(set) var shutdownPending = false
    @Published private(set) var interrupted = false
    @Published private(set) var message: String?
    @Published private(set) var stopped = false
    private(set) var epoch = UUID()
    private(set) var record = Record()
    let file: URL
    var write: (Data, URL) throws -> Void = DurableFile.write
    var onEnable: (() -> Void)?
    var onDisable: (() -> Void)?
    var onChange: (() -> Void)?
    private var protected = false
    private(set) var exiting = false
    var allowsActivation: Bool { enabled && protected && !exiting }
    func beginExit() { exiting = true; onChange?() }
    func cancelExit() { exiting = false; onChange?() }
    private var eligibleEpoch: UUID?

    init(file: URL) {
        self.file = file
        do {
            if FileManager.default.fileExists(atPath: file.path) {
                record = try JSONDecoder().decode(Record.self, from: Data(contentsOf: file))
                interrupted = record.sessionOpen
                if interrupted {
                    record.enabled = false; record.automaticEligible = false; record.shutdownPending = true
                }
            }
            record.sessionOpen = true
            try persist()
            protected = true
            enabled = record.enabled && !record.shutdownPending
        } catch {
            record.enabled = false; record.automaticEligible = false; record.shutdownPending = true
            savingFailed = true; interrupted = true
        }
        shutdownPending = record.shutdownPending
    }
    var canEnable: Bool { !exiting && !shutdownPending && !stopping && !savingFailed }
    var automaticEligible: Bool { enabled && protected && record.automaticEligible }
    var waitingForStart: Bool { enabled && !record.automaticEligible }
    var hasEligibilityRetry: Bool { enabled && eligibleEpoch == epoch && savingFailed }

    func setEnabled(_ value: Bool) {
        guard value != enabled else { return }
        epoch = UUID(); eligibleEpoch = nil; stopped = false; message = nil
        if value {
            guard canEnable else { return }
            record.enabled = true; record.sessionOpen = true; record.automaticEligible = false
            do {
                try persist(); protected = true; enabled = true; interrupted = false
                onEnable?()
            } catch {
                record.enabled = false; enabled = false
                message = "Switchboard couldn’t save your opt-in. Try turning on experimental features again."
            }
        } else {
            enabled = false; record.enabled = false; record.automaticEligible = false
            record.shutdownPending = true; shutdownPending = true
            onDisable?()
            saveOff()
        }
        onChange?()
    }
    func saveOff() {
        guard !enabled else { return }
        record.enabled = false; record.automaticEligible = false; record.sessionOpen = true
        do {
            try persist(); protected = true; savingFailed = false
            message = "Experimental features preference saved."
        } catch { savingFailed = true }
        onChange?()
    }
    func adoptLegacyOwner(_ owner: OwnedProcess?, unresolved: Bool = false) {
        guard record.ingressOwner == nil, record.ingressInstance == nil else { return }
        record.ingressOwner = owner
        record.ingressUnresolved = unresolved
        record.shutdownPending = true; shutdownPending = true
        do { try persist() } catch { savingFailed = true }
    }
    func protectIngress(instance: String, owner: OwnedProcess?) throws {
        guard allowsActivation else { throw PublicSharingIPCError.interrupted }
        record.ingressInstance = instance; record.ingressOwner = owner; record.ingressUnresolved = false
        record.shutdownPending = true
        try persist()
    }
    func recordLaunch(_ directory: URL) throws {
        guard allowsActivation else { throw PublicSharingIPCError.interrupted }
        record.launches.append(directory.path)
        try persist()
    }
    func shutdownStarted() { stopping = true; shutdownPending = true; onChange?() }
    func shutdownFinished(_ confirmed: Bool) {
        stopping = false; shutdownPending = !confirmed; record.shutdownPending = !confirmed
        stopped = confirmed
        if confirmed {
            record.ingressInstance = nil; record.ingressOwner = nil; record.ingressUnresolved = false; record.launches = []
        }
        do { try persist() } catch { savingFailed = true }
        onChange?()
    }
    func verifiedStart(epoch expected: UUID) {
        guard enabled, epoch == expected else { return }
        eligibleEpoch = expected; record.automaticEligible = true
        do { try persist(); savingFailed = false } catch {
            record.automaticEligible = false; savingFailed = true
        }
        onChange?()
    }
    func retryEligibility() { guard hasEligibilityRetry else { return }; verifiedStart(epoch: epoch) }
    func invalidateVerifiedStart() { eligibleEpoch = nil }
    func cleanExit() throws {
        guard !record.shutdownPending, !shutdownPending, !stopping, !savingFailed else { throw PublicSharingIPCError.interrupted }
        record.sessionOpen = false
        try persist()
    }
    private func persist() throws { try write(JSONEncoder().encode(record), file) }
}

enum DurableFile {
    static func write(_ data: Data, _ file: URL) throws {
        let parent = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let temporary = parent.appendingPathComponent(".policy-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard FileManager.default.createFile(atPath: temporary.path, contents: data,
                                             attributes: [.posixPermissions: 0o600]) else {
            throw ManagerError.invalid("Could not save experimental features preference.")
        }
        let fd = open(temporary.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer { close(fd) }
        guard fsync(fd) == 0, rename(temporary.path, file.path) == 0 else { throw POSIXError(.EIO) }
        let directory = open(parent.path, O_RDONLY)
        guard directory >= 0 else { throw POSIXError(.EIO) }
        defer { close(directory) }
        guard fsync(directory) == 0 else { throw POSIXError(.EIO) }
    }
}
