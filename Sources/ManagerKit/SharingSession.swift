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
    private weak var manager: Manager?
    private var child: CloudflaredConnector?
    private var operation: Task<Void, Never>?
    private var health: Task<Void, Never>?
    private var attempt = UUID()
    private var unconfirmedRetirement = false
    private var automaticAttempted = false

    init(manager: Manager) { self.manager = manager }

    var canStart: Bool {
        manager?.publicSharingIPC.capability?.modes.contains(mode) == true &&
            !busy && child == nil && !unconfirmedRetirement && (mode == .instant || reservation != nil)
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

    func updateReadiness() {
        guard let manager else { return }
        objectWillChange.send()
        if manager.publicSharingIPC.capability == nil { urls = nil }
        guard !automaticAttempted, manager.publicSharingIPC.capability != nil else { return }
        automaticAttempted = true
        if let stored = UserDefaults.standard.string(forKey: preferencesKey + ":mode"),
           let value = PublicSharingMode(rawValue: stored) { mode = value }
        if let file = directory?.appendingPathComponent("stable.json"), let data = try? Data(contentsOf: file) {
            reservation = try? JSONDecoder().decode(CloudflareProvider.Reservation.self, from: data)
        }
        if autostart(mode), canStart { start() }
    }

    func select(_ destination: PublicSharingMode) async {
        guard destination != mode else { return }
        if canStop, !(await stop()) { return }
        mode = destination
        UserDefaults.standard.set(mode.rawValue, forKey: preferencesKey + ":mode")
    }

    func regenerateInstant() async {
        guard mode == .instant, urls != nil, await stop() else { return }
        start()
    }

    func start() {
        guard canStart else { return }
        begin(zone: nil, provider: nil)
    }

    func provision(_ zone: CloudflareProvider.Zone, provider: CloudflareProvider) {
        guard mode == .stable, reservation == nil, !canStop,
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
                let helperTask = Task.detached { try await CloudflaredInstaller.install(in: helperRoot) }
                let helper = try await withTaskCancellationHandler {
                    try await helperTask.value
                } onCancel: { helperTask.cancel() }
                try Task.checkCancellation()
                let identity = try SharingIdentity.loadOrCreate(dataPath: manager.settings.dataPath, scratch: run)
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
                        let (saved, connector) = try await provider.reserve(zone: zone, ingress: ingress, ca: ca)
                        try GitHubToken.save(connector, service: credentialService)
                        try JSONEncoder().encode(saved).write(to: directory.appendingPathComponent("stable.json"), options: .atomic)
                        reservation = saved
                    }
                    guard let reservation, reservation.ingress == target,
                          let connector = try GitHubToken.read(service: credentialService) else {
                        throw ManagerError.invalid("Stable Link needs its saved endpoint and connector credential. Check local recovery.")
                    }
                    token = connector
                    stableOrigin = try PublicSharingProof.origin(reservation.origin, mode: .stable)
                }
                try Task.checkCancellation()
                let owned = try CloudflaredConnector(helper: helper, directory: run, ingress: ingress, ca: ca, token: token)
                child = owned
                owned.onExit = { [weak self, weak owned] in
                    guard let self, let owned, self.child === owned, self.attempt == current else { return }
                    Task { _ = await self.stop(); self.failure = "The Cloudflare helper exited." }
                }
                status = "Checking public access…"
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
                let verified = try await manager.verifySharingCandidate(origin: origin, mode: selected, generation: generation, staged: staged) {
                    self.attempt == current && self.child === owned && owned.isRunning && !owned.invalidAnnouncement
                }
                guard attempt == current, !Task.isCancelled else { return }
                urls = verified
                status = "Online"
                monitor(owned: owned, origin: origin, mode: selected, generation: generation, attempt: current)
            } catch {
                guard attempt == current else { return }
                operation = nil
                let message = (error as? PublicSharingIPCError) == .stableEndpointRecoveryRequired
                    ? "Stable Link needs local recovery of its saved endpoint or certificate before it can start."
                    : (error as? ManagerError)?.localizedDescription ?? "Public access could not be verified. Try again."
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
        guard let manager else { return false }
        let stopped = UUID()
        attempt = stopped
        let pending = operation
        pending?.cancel()
        health?.cancel()
        health = nil
        operation = nil
        urls = nil
        status = "Stopping…"
        busy = true
        let off = try? await manager.sharingCommand("stop")
        let acknowledged = off?.state == "off"
        _ = await pending?.value
        guard attempt == stopped else { return false }
        if acknowledged {
            let exited = await child?.waitForExit() ?? true
            guard attempt == stopped else { return false }
            if exited { child = nil }
            unconfirmedRetirement = !exited
        } else {
            unconfirmedRetirement = true
        }
        busy = false
        status = unconfirmedRetirement ? "Stop could not be confirmed" : "Off"
        return !unconfirmedRetirement
    }

    func ownerStopping() {
        attempt = UUID()
        operation?.cancel()
        health?.cancel()
        health = nil
        urls = nil
    }

    func ownerLost() {
        attempt = UUID()
        operation?.cancel()
        operation = nil
        health?.cancel()
        health = nil
        child?.close()
        child = nil
        urls = nil
        busy = false
        unconfirmedRetirement = false
        status = "Off"
    }
}
