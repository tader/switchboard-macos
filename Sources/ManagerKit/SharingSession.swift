import Combine
import CryptoKit
import Foundation

@MainActor final class SharingSession: ObservableObject {
    @Published private(set) var mode: PublicSharingMode = .instant
    @Published private(set) var urls: PublicSharingReply.URLs?
    @Published private(set) var status = "Off"
    @Published private(set) var busy = false
    @Published private(set) var failure: String?
    @Published private(set) var reservation: CloudflareProvider.Reservation?
    var loadIdentity = SharingIdentity.loadOrCreate
    var saveConnector: (String, String) throws -> Void = { try GitHubToken.save($0, service: $1) }
    var readConnector: (String) throws -> String? = { try GitHubToken.read(service: $0) }
    var installHelper: @Sendable (URL) async throws -> URL = { try await CloudflaredInstaller.install(in: $0) }
    private weak var manager: Manager?
    private var child: CloudflaredConnector?
    private var operation: Task<Void, Never>?
    private var health: Task<Void, Never>?
    private var attempt = UUID()
    private var unconfirmedRetirement = false
    private var ownerRetiring = false
    private var automaticAttempted = false
    private var rotationPending = false
    private var activeGeneration: String?

    init(manager: Manager) { self.manager = manager }

    var canStart: Bool {
        manager?.publicSharingIPC.capability?.modes.contains(mode) == true &&
            !ownerRetiring && !busy && child == nil && !unconfirmedRetirement &&
            (mode == .instant || (reservation != nil && !rotationPending))
    }

    var needsHelper: Bool {
        guard let manager else { return true }
        let root = URL(fileURLWithPath: manager.settings.statePath).appendingPathComponent("cloudflared")
        return !CloudflaredInstaller.hasInstalledHelper(in: root)
    }

    var stableCleanupPending: Bool { rotationPending }

    var canRotateStable: Bool {
        !ownerRetiring && mode == .stable && reservation != nil && !busy && !unconfirmedRetirement &&
            manager?.publicSharingIPC.capability?.modes.contains(.stable) == true &&
            (child == nil || urls != nil || rotationPending)
    }

    var canStop: Bool { operation != nil || child != nil || unconfirmedRetirement }

    private var directory: URL? {
        manager.map { URL(fileURLWithPath: $0.settings.dataPath).appendingPathComponent(".public-sharing") }
    }

    private var preferencesKey: String {
        "public-sharing:" + (directory?.path ?? "")
    }

    private var credentialService: String { "nl.tader.Switchboard.connector:" + (directory?.path ?? "") }

    func autostart(_ mode: PublicSharingMode) -> Bool {
        UserDefaults.standard.bool(forKey: preferencesKey + ":autostart:" + mode.rawValue)
    }

    func setAutostart(_ enabled: Bool, for mode: PublicSharingMode) {
        UserDefaults.standard.set(enabled, forKey: preferencesKey + ":autostart:" + mode.rawValue)
        objectWillChange.send()
    }

    func capabilityLost() {
        urls = nil
    }

    func updateReadiness() {
        guard let manager else { return }
        objectWillChange.send()
        if manager.publicSharingIPC.capability == nil { urls = nil }
        guard !ownerRetiring, !automaticAttempted, manager.publicSharingIPC.capability != nil else { return }
        automaticAttempted = true
        if let stored = UserDefaults.standard.string(forKey: preferencesKey + ":mode"),
           let value = PublicSharingMode(rawValue: stored) { mode = value }
        if let file = directory?.appendingPathComponent("stable.json"), let data = try? Data(contentsOf: file) {
            reservation = try? JSONDecoder().decode(CloudflareProvider.Reservation.self, from: data)
        }
        if let directory {
            do {
                if let rotation = try StableRotation.load(from: directory) {
                    rotationPending = true
                    reservation = rotation.retained
                    failure = "Finish the pending Stable Link cleanup with your Cloudflare API token."
                }
            } catch {
                rotationPending = true
                failure = "The Stable Link rotation journal needs local recovery."
            }
        }
        if autostart(mode), canStart { start() }
    }

    func select(_ destination: PublicSharingMode) async {
        guard !ownerRetiring, destination != mode else { return }
        if canStop, !(await stop()) { return }
        mode = destination
        UserDefaults.standard.set(mode.rawValue, forKey: preferencesKey + ":mode")
    }

    func regenerateInstant() async {
        guard mode == .instant, urls != nil, await stop() else { return }
        start()
    }

    func rotateStable(provider: CloudflareProvider) {
        guard canRotateStable, let reservation, let manager, let directory else { return }
        let current = attempt
        let liveChild = child
        let previousGeneration = activeGeneration
        let previousURLs = urls
        health?.cancel()
        health = nil
        busy = true
        failure = nil
        operation = Task { [weak self] in
            guard let self else { return }
            defer {
                if attempt == current {
                    operation = nil
                    busy = false
                    if let liveChild, let activeGeneration, let urls, let origin = URL(string: urls.web)?.host,
                       let activeOrigin = try? PublicSharingProof.origin("https://" + origin, mode: .stable) {
                        monitor(owned: liveChild, origin: activeOrigin, mode: .stable, generation: activeGeneration, attempt: current)
                    }
                }
            }
            var candidateGeneration: String?
            do {
                let zone = try await provider.verify(account: reservation.account, zone: reservation.zone)
                if var pending = try StableRotation.load(from: directory) {
                    try await reconcileRotation(&pending, in: directory, manager: manager)
                    try await pending.finish(in: directory, provider: provider)
                    self.reservation = pending.retained
                    rotationPending = false
                    return
                }
                let replacement = try provider.replacement(for: reservation, zone: zone)
                var journal = StableRotation(old: reservation, replacement: replacement)
                try journal.save(in: directory)
                rotationPending = true
                let ca = directory.appendingPathComponent("origin-ca.pem")
                try await provider.setRoutes([reservation, replacement], ca: ca)
                journal.replacement = try await provider.addDNS(replacement)
                try journal.save(in: directory)
                try Task.checkCancellation()
                if let liveChild {
                    let identity = try SharingIdentity.loadOrCreate(dataPath: manager.settings.dataPath, scratch: directory)
                    let prepared = try await manager.sharingCommand("prepare", mode: .stable,
                        parameters: ["cert": identity.certificate, "key": identity.privateKey])
                    candidateGeneration = prepared.generation
                    guard let generation = candidateGeneration, prepared.ingressUrl == reservation.ingress,
                          let fingerprint = prepared.fingerprint256, identity.matches(fingerprint: fingerprint) else {
                        throw ManagerError.invalid("The replacement did not use the saved Stable endpoint.")
                    }
                    let staged = try await manager.sharingCommand("stage",
                        parameters: ["generation": generation, "origin": replacement.origin])
                    let origin = try PublicSharingProof.origin(replacement.origin, mode: .stable)
                    let verified = try await manager.verifySharingCandidate(
                        origin: origin, mode: .stable, generation: generation, staged: staged,
                        revokeOnFailure: false, willCommit: {
                            guard let instance = manager.publicSharingIPC.capability?.instance,
                                  let previousGeneration else { throw PublicSharingIPCError.interrupted }
                            journal.intent = .init(instance: instance, previous: previousGeneration, candidate: generation)
                            try journal.save(in: directory)
                            self.urls = nil
                        }, didCommit: {
                            journal.committed = true
                            journal.intent = nil
                            try journal.save(in: directory)
                        }
                    ) { self.attempt == current && self.child === liveChild && liveChild.isRunning }
                    journal.committed = true
                    try journal.save(in: directory)
                    activeGeneration = generation
                    urls = verified
                } else {
                    journal.committed = true
                    try journal.save(in: directory)
                }
                self.reservation = journal.retained
                try await journal.finish(in: directory, provider: provider)
                rotationPending = false
            } catch {
                guard attempt == current else { return }
                if rotationPending, var pending = try? StableRotation.load(from: directory) {
                    do {
                        try await reconcileRotation(&pending, in: directory, manager: manager)
                        if let candidateGeneration, activeGeneration != candidateGeneration {
                            _ = try? await manager.sharingCommand("revoke", parameters: ["generation": candidateGeneration])
                            if pending.committed {
                                urls = nil
                                activeGeneration = nil
                                status = "Stable Link needs recovery"
                            } else if manager.publicSharingIPC.capability != nil {
                                urls = previousURLs
                            }
                        }
                        try await pending.finish(in: directory, provider: provider)
                        self.reservation = pending.retained
                        rotationPending = false
                    } catch { }
                }
                if rotationPending {
                    failure = "Stable Link change is incomplete. Use your Cloudflare API token to finish cleanup."
                } else {
                    failure = (error as? ManagerError)?.localizedDescription ?? "Stable Link could not be regenerated."
                }
            }
        }
    }

    private func reconcileRotation(_ pending: inout StableRotation, in directory: URL, manager: Manager) async throws {
        guard let intent = pending.intent else { return }
        guard let instance = manager.publicSharingIPC.capability?.instance else { throw PublicSharingIPCError.unavailable }
        let snapshot = instance == intent.instance ? try await manager.sharingCommand("status") : nil
        guard manager.publicSharingIPC.capability?.instance == instance,
              pending.reconcile(instance: instance, snapshot: snapshot) else { throw PublicSharingIPCError.interrupted }
        try pending.save(in: directory)
    }

    func start() {
        guard canStart else { return }
        begin(zone: nil, provider: nil)
    }

    func provision(_ zone: CloudflareProvider.Zone, provider: CloudflareProvider) {
        guard !ownerRetiring, mode == .stable, reservation == nil, !canStop,
              manager?.publicSharingIPC.capability?.modes.contains(.stable) == true else { return }
        begin(zone: zone, provider: provider)
    }

    private func begin(zone: CloudflareProvider.Zone?, provider: CloudflareProvider?) {
        guard let manager, let directory else { return }
        let selected = mode
        let current = UUID()
        attempt = current
        busy = true
        failure = nil
        status = "Preparing Cloudflare helper…"
        operation = Task { [weak self] in
            guard let self else { return }
            let helperRoot = URL(fileURLWithPath: manager.settings.statePath).appendingPathComponent("cloudflared")
            let run = helperRoot.appendingPathComponent(UUID().uuidString)
            defer {
                if child == nil { try? FileManager.default.removeItem(at: run) }
                if attempt == current { busy = false; operation = nil }
            }
            do {
                try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                let helper: URL?
                if zone == nil {
                    status = needsHelper ? "Downloading Cloudflare helper…" : "Verifying Cloudflare helper…"
                    let install = installHelper
                    let helperTask = Task.detached { try await install(helperRoot) }
                    helper = try await withTaskCancellationHandler {
                        try await helperTask.value
                    } onCancel: { helperTask.cancel() }
                } else {
                    helper = nil
                }
                try Task.checkCancellation()
                let identity = try loadIdentity(manager.settings.dataPath, run)
                let ca = directory.appendingPathComponent("origin-ca.pem")
                try identity.certificate.write(to: ca, atomically: true, encoding: .utf8)
                let prepared = try await manager.sharingCommand("prepare", mode: selected,
                    parameters: ["cert": identity.certificate, "key": identity.privateKey])
                guard let generation = prepared.generation, let target = prepared.ingressUrl,
                      let ingress = URL(string: target), let port = ingress.port, (1...65535).contains(port),
                      target == "https://127.0.0.1:\(port)",
                      let fingerprint = prepared.fingerprint256, identity.matches(fingerprint: fingerprint) else {
                    throw ManagerError.invalid("Switchboard returned an invalid private ingress identity.")
                }

                var token: String?
                var stableOrigin: URL?
                if selected == .stable {
                    if let zone, let provider {
                        status = "Reserving a Cloudflare hostname…"
                        let provision = try StableProvision.load(from: directory) ?? StableProvision(zone: zone, ingress: ingress)
                        guard provision.matches(zone: zone, ingress: ingress) else {
                            throw ManagerError.invalid("Resume Stable Link setup with the original account, zone and local endpoint.")
                        }
                        try provision.save(in: directory)
                        let (saved, connector) = try await provider.reserve(provision, ca: ca)
                        try Task.checkCancellation()
                        try saveConnector(connector, credentialService)
                        try JSONEncoder().encode(saved).write(to: directory.appendingPathComponent("stable.json"), options: .atomic)
                        reservation = saved
                        try? StableProvision.finish(in: directory)
                        let off = try await manager.sharingCommand("stop")
                        guard off.state == "off" else { throw PublicSharingIPCError.rejected }
                        status = "Ready to start"
                        return
                    }
                    guard let reservation, reservation.ingress == target,
                          let connector = try readConnector(credentialService) else {
                        throw ManagerError.invalid("Stable Link needs its saved endpoint and connector credential. Check local recovery.")
                    }
                    token = connector
                    stableOrigin = try PublicSharingProof.origin(reservation.origin, mode: .stable)
                }
                try Task.checkCancellation()
                guard let helper else { throw PublicSharingIPCError.interrupted }
                status = "Starting link…"
                let owned = try CloudflaredConnector(helper: helper, directory: run, ingress: ingress, ca: ca, token: token)
                attach(owned)
                status = "Waiting for public address…"
                var origin = stableOrigin
                for _ in 0..<150 {
                    if origin != nil || !owned.isRunning || owned.invalidAnnouncement { break }
                    origin = owned.origin
                    if origin == nil { try await Task.sleep(for: .milliseconds(200)) }
                }
                guard let origin, owned.isRunning, !owned.invalidAnnouncement else {
                    throw ManagerError.invalid("The Cloudflare helper did not announce a valid address.")
                }
                if selected == .instant {
                    let digest = SHA256.hash(data: Data(origin.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
                    let history = directory.appendingPathComponent("instant-hosts")
                    var used = Set((try? String(contentsOf: history, encoding: .utf8))?.split(separator: "\n").map(String.init) ?? [])
                    guard used.insert(digest).inserted else {
                        throw ManagerError.invalid("Cloudflare reused a retired Instant Link address.")
                    }
                    try used.sorted().joined(separator: "\n").write(to: history, atomically: true, encoding: .utf8)
                }
                let staged = try await manager.sharingCommand("stage", parameters: ["generation": generation, "origin": origin.absoluteString])
                status = "Checking public access…"
                let verified = try await manager.verifySharingCandidate(origin: origin, mode: selected, generation: generation, staged: staged) {
                    self.attempt == current && self.child === owned && owned.isRunning && !owned.invalidAnnouncement
                }
                guard attempt == current, !Task.isCancelled else { return }
                activeGeneration = generation
                urls = verified
                status = "Online"
                monitor(owned: owned, origin: origin, mode: selected, generation: generation, attempt: current)
            } catch {
                guard attempt == current else { return }
                operation = nil
                let message = (error as? PublicSharingIPCError) == .stableEndpointRecoveryRequired
                    ? "Stable Link needs local recovery of its saved endpoint or certificate before it can start."
                    : PublicSharingProof.failureMessage(for: error)
                        ?? (error as? ManagerError)?.localizedDescription ?? "Public access could not be verified. Try again."
                _ = await stop()
                failure = message
            }
        }
    }

    private func monitor(owned: CloudflaredConnector, origin: URL, mode: PublicSharingMode,
                         generation: String, attempt current: UUID) {
        health?.cancel()
        health = Task { [weak self, weak owned] in
            guard let self, let owned, let manager else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(12)) } catch { return }
                guard self.attempt == current, child === owned, owned.isRunning else { return }
                do {
                    if owned.invalidAnnouncement { throw PublicSharingProofError.invalidOrigin }
                    try await PublicSharingProof.verifyDiscovery(origin: origin)
                    guard self.attempt == current else { return }
                    if urls != nil { continue }
                } catch {
                    guard self.attempt == current, !Task.isCancelled else { return }
                }
                urls = nil
                status = "Reconnecting…"
                if owned.invalidAnnouncement {
                    Task { _ = await self.stop(); self.failure = "The helper announced conflicting public addresses." }
                    return
                }
                do {
                    let suspended = try await manager.sharingCommand("suspend", parameters: ["generation": generation])
                    guard suspended.state == "suspended" else { throw PublicSharingIPCError.rejected }
                } catch {
                    guard self.attempt == current else { return }
                    Task { _ = await self.stop() }
                    return
                }
                while self.attempt == current && !Task.isCancelled && owned.isRunning {
                    do {
                        let staged = try await manager.sharingCommand("recover", parameters: ["generation": generation])
                        let verified = try await manager.verifySharingCandidate(
                            origin: origin, mode: mode, generation: generation, staged: staged, revokeOnFailure: false
                        ) { self.attempt == current && self.child === owned && owned.isRunning && !owned.invalidAnnouncement }
                        guard self.attempt == current else { return }
                        urls = verified
                        status = "Online"
                        break
                    } catch {
                        guard self.attempt == current, !Task.isCancelled, !owned.invalidAnnouncement else { return }
                        let suspended = try? await manager.sharingCommand("suspend", parameters: ["generation": generation])
                        guard suspended?.state == "suspended" else {
                            Task { _ = await self.stop() }
                            return
                        }
                        do { try await Task.sleep(for: .seconds(3)) } catch { return }
                    }
                }
            }
        }
    }

    @discardableResult func stop() async -> Bool {
        guard !ownerRetiring, let manager else { return false }
        let stopped = UUID()
        attempt = stopped
        let pending = operation
        pending?.cancel()
        health?.cancel()
        health = nil
        operation = nil
        urls = nil
        activeGeneration = nil
        status = "Stopping…"
        busy = true
        let off = try? await manager.sharingCommand("stop")
        let acknowledged = off?.state == "off"
        guard attempt == stopped else { return false }
        if acknowledged {
            let exited = await child?.waitForExit() ?? true
            guard attempt == stopped else { return false }
            if exited { child = nil }
            unconfirmedRetirement = !exited
        } else {
            unconfirmedRetirement = true
        }
        _ = await pending?.value
        guard attempt == stopped else { return false }
        busy = false
        status = unconfirmedRetirement ? "Stop could not be confirmed" : "Off"
        return !unconfirmedRetirement
    }

    func attach(_ owned: CloudflaredConnector) {
        let current = attempt
        child = owned
        owned.onExit = { [weak self, weak owned] in
            guard let self, let owned, self.child === owned, self.attempt == current else { return }
            Task { _ = await self.stop(); self.failure = "The Cloudflare helper exited." }
        }
    }

    func ownerStopping() {
        attempt = UUID()
        operation?.cancel()
        health?.cancel()
        health = nil
        urls = nil
    }

    func ownerLost() {
        guard !ownerRetiring else { return }
        attempt = UUID()
        let pending = operation
        pending?.cancel()
        operation = nil
        health?.cancel()
        health = nil
        urls = nil
        activeGeneration = nil
        unconfirmedRetirement = false
        guard child != nil || pending != nil else {
            busy = false
            status = "Off"
            return
        }
        ownerRetiring = true
        busy = true
        status = "Stopping…"
        let retiring = child
        retiring?.close()
        Task { [weak self] in
            _ = await pending?.value
            while retiring?.isRunning == true {
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard let self else { return }
            self.child = nil
            self.ownerRetiring = false
            self.busy = false
            self.status = "Off"
            self.updateReadiness()
        }
    }
}
