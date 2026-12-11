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
    var loadIdentity: @Sendable (String, URL) throws -> SharingIdentity = { try SharingIdentity.loadOrCreate(dataPath: $0, scratch: $1) }
    var saveConnector: @Sendable (String, String) throws -> Void = { try GitHubToken.save($0, service: $1) }
    var readConnector: @Sendable (String) throws -> String? = { try GitHubToken.read(service: $0) }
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
    @Published private(set) var rotationNeedsToken = false
    private var settingsTaskRunning = false
    @Published private(set) var settingsChange: StableSettingsChange?
    @Published private(set) var settingsJournalUnreadable = false
    var saveManagement: @Sendable (String, String) throws -> Void = { try GitHubToken.save($0, service: $1) }
    var readManagement: @Sendable (String) throws -> String? = { try GitHubToken.read(service: $0) }
    var removeCredential: @Sendable (String) throws -> Void = { try GitHubToken.remove(service: $0) }
    private var activeGeneration: String?
    private var recovery: Task<Void, Never>?
    private var legacyRecoveryRequested = false
    private let policy: ExperimentalPolicy
    var waitingForExplicitStart: Bool { policy.waitingForStart || (mode == .stable && reservation?.explicitStartRequired == true) }
    var eligibilitySaveFailed: Bool { policy.hasEligibilityRetry }
    func retryEligibility() { if urls != nil { policy.retryEligibility() } }
    var consentEpoch: UUID { policy.epoch }
    var consentEnabled: Bool { policy.enabled }
    private func checkConsent(_ epoch: UUID, _ instance: String?) throws {
        try Task.checkCancellation()
        guard policy.allowsActivation, policy.epoch == epoch,
              manager?.publicSharingIPC.capability?.instance == instance else { throw PublicSharingIPCError.interrupted }
    }

    func consentChanged() {
        objectWillChange.send()
        if policy.enabled && recovery == nil { automaticAttempted = false; updateReadiness() }
    }

    func recoverOnLaunch() {
        guard manager != nil else { return }
        // Scan only this installation's helper run directories. Existing saved
        // autostart and Stable configuration never imply consent.
        let legacy = manager?.settings.configured == true &&
            FileManager.default.fileExists(atPath: manager!.settingsURL.path) &&
            (directory.map { FileManager.default.fileExists(atPath: $0.path) } ?? false)
        legacyRecoveryRequested = legacy
        if policy.shutdownPending || (!policy.enabled && legacy) {
            let lockExists = manager.map { FileManager.default.fileExists(atPath: URL(fileURLWithPath: $0.settings.dataPath).appendingPathComponent(".server-lock").path) } ?? false
            policy.adoptLegacyOwner(manager?.sharingCoreIdentity, unresolved: lockExists && manager?.sharingCoreIdentity == nil)
            consentRevoked()
        }
    }

    func consentRevoked() {
        attempt = UUID(); operation?.cancel(); health?.cancel(); health = nil
        urls = nil; activeGeneration = nil; automaticAttempted = true
        policy.invalidateVerifiedStart()
        guard recovery == nil else { return }
        policy.shutdownStarted()
        recovery = Task { [weak self] in
            guard let self else { return }
            let confirmed = await stop()
            if self.policy.stopping { self.policy.shutdownFinished(confirmed) }
            self.recovery = nil
        }
    }

    init(manager: Manager) { self.manager = manager; self.policy = manager.experimentalPolicy }

    var canStart: Bool {
        policy.allowsActivation && recovery == nil && manager?.publicSharingIPC.capability?.modes.contains(mode) == true &&
            !ownerRetiring && !busy && !settingsTaskRunning && child == nil && !unconfirmedRetirement &&
            (mode == .instant || (reservation != nil && !rotationPending && !settingsJournalUnreadable && (settingsChange?.provision == nil || settingsChange?.version == reservation?.managementVersion)))
    }

    var needsHelper: Bool {
        guard let manager else { return true }
        let root = URL(fileURLWithPath: manager.settings.statePath).appendingPathComponent("cloudflared")
        return !CloudflaredInstaller.hasInstalledHelper(in: root)
    }

    var stableCleanupPending: Bool { rotationPending }

    var canEditStable: Bool {
        policy.allowsActivation && recovery == nil && !ownerRetiring && mode == .stable && reservation != nil &&
            !busy && !settingsTaskRunning && !rotationPending && !settingsJournalUnreadable &&
            manager?.publicSharingIPC.capability?.modes.contains(.stable) == true
    }

    var canReplaceStable: Bool {
        canEditStable && !canStop && !unconfirmedRetirement && policy.record.launches.isEmpty &&
            policy.record.ingressInstance == nil && !policy.record.ingressUnresolved && policy.record.ingressOwner == nil
    }

    var canRotateStable: Bool {
        policy.allowsActivation && recovery == nil && !ownerRetiring && mode == .stable && reservation != nil && !busy && !settingsTaskRunning && settingsChange == nil && !settingsJournalUnreadable && !unconfirmedRetirement &&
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

    private func managementService(account: String, zone: String, version: UUID) -> String {
        "nl.tader.Switchboard.cloudflare-management:" + (directory?.path ?? "") + ":\(account):\(zone):\(version)"
    }

    private func managementService(_ saved: CloudflareProvider.Reservation) -> String? {
        saved.managementVersion.map { managementService(account: saved.account, zone: saved.zone, version: $0) }
    }

    private func connectorService(_ saved: CloudflareProvider.Reservation) -> String {
        saved.connectorScoped == true ? credentialService + ":" + saved.tunnel : credentialService
    }

    func managementToken(for saved: CloudflareProvider.Reservation) async throws -> String? {
        guard let service = managementService(saved) else { return nil }
        let read = readManagement
        do {
            return try await Task.detached { try read(service) }.value
        } catch {
            throw ManagerError.invalid("Unlock Keychain and try again, or enter a Cloudflare token.")
        }
    }

    private func stageCredential(_ token: String, service: String, connector: Bool = false) async throws {
        let save = connector ? saveConnector : saveManagement
        let read = connector ? readConnector : readManagement
        do {
            try await Task.detached {
                try save(token, service)
                guard try read(service) == token else { throw PublicSharingIPCError.interrupted }
            }.value
        } catch {
            throw ManagerError.invalid("Could not verify the saved Cloudflare credential. Unlock Keychain and try again.")
        }
    }

    private func discardCredential(_ service: String?) async throws {
        guard let service else { return }
        let remove = removeCredential
        do {
            try await Task.detached { try remove(service) }.value
        } catch {
            throw ManagerError.invalid("Unlock Keychain and retry Stable Link cleanup.")
        }
    }

    private func writeReservation(_ value: CloudflareProvider.Reservation, in directory: URL) throws {
        try JSONEncoder().encode(value).write(to: directory.appendingPathComponent("stable.json"), options: .atomic)
        reservation = value
    }

    func verifyStableDraft(account: String, zone: String, provider: CloudflareProvider,
                           expected: CloudflareProvider.Reservation?, epoch: UUID) async throws -> CloudflareProvider.Zone {
        let instance = manager?.publicSharingIPC.capability?.instance
        guard instance != nil else { throw PublicSharingIPCError.unavailable }
        let scoped = provider.fenced {
            try self.checkConsent(epoch, instance)
            guard self.mode == .stable, self.reservation == expected else { throw PublicSharingIPCError.interrupted }
        }
        return try await scoped.verify(account: account, zone: zone)
    }

    var cleanupOwner: CloudflareProvider.Reservation? {
        guard let change = settingsChange,
              change.provision == nil || change.version == reservation?.managementVersion else { return nil }
        return change.previous
    }

    func saveStableSettings(_ zone: CloudflareProvider.Zone, provider: CloudflareProvider,
                            expected: CloudflareProvider.Reservation, epoch: UUID) async throws {
        let replacing = expected.account != zone.account || expected.zone != zone.id
        guard (replacing ? canReplaceStable : canEditStable),
              let directory, expected.valid, reservation == expected, policy.epoch == epoch,
              let instance = manager?.publicSharingIPC.capability?.instance else { throw PublicSharingIPCError.interrupted }
        if let pending = settingsChange {
            guard replacing, pending.previous == expected, pending.provision?.zone == zone.id,
                  pending.provision?.account == zone.account, pending.provision?.domain == zone.domain else {
                throw ManagerError.invalid("Finish the pending Stable Link change before making another change.")
            }
        }

        let current = attempt
        let provider = provider.fenced {
            try self.checkConsent(epoch, instance)
            guard self.attempt == current, self.mode == .stable, self.reservation == expected else {
                throw PublicSharingIPCError.interrupted
            }
        }
        settingsTaskRunning = true
        busy = true
        failure = nil
        defer {
            settingsTaskRunning = false
            if status != "Stopping…" { busy = false }
            objectWillChange.send()
        }
        let confirmed = try await provider.verify(account: zone.account, zone: zone.id)
        guard confirmed.domain == zone.domain else {
            throw ManagerError.invalid("The Cloudflare domain changed. Verify the destination again.")
        }
        let version = settingsChange?.version ?? UUID()
        let service = managementService(account: zone.account, zone: zone.id, version: version)
        if replacing {
            guard let ingress = URL(string: expected.ingress) else { throw PublicSharingIPCError.interrupted }
            let provision = settingsChange?.provision ?? StableProvision(zone: zone, ingress: ingress)
            guard provision.matches(zone: zone, ingress: ingress) else { throw PublicSharingIPCError.interrupted }
            let initial = try await manager?.sharingCommand("status")
            try provider.authorization()
            guard initial?.state == "off", initial?.urls == nil else {
                throw ManagerError.invalid("Confirm that sharing is off before replacing the Stable Link.")
            }
            let change = StableSettingsChange(previous: expected, version: version, provision: provision, probe: nil)
            try change.save(in: directory)
            settingsChange = change
            try await stageCredential(provider.token, service: service)
            try provider.authorization()
            let ca = directory.appendingPathComponent("origin-ca.pem")
            let (candidate, connector) = try await provider.reserve(provision, ca: ca)
            try await provider.verifyConfiguration(candidate, ca: ca)
            guard candidate.tunnel != expected.tunnel, try await provider.ownedDNS(candidate) != nil else {
                throw ManagerError.invalid("Verify the replacement tunnel and DNS record in Cloudflare.")
            }
            var saved = candidate
            saved.managementVersion = version
            saved.connectorScoped = true
            saved.explicitStartRequired = true
            try await stageCredential(connector, service: connectorService(saved), connector: true)
            try provider.authorization()
            let off = try await manager?.sharingCommand("status")
            try provider.authorization()
            guard off?.state == "off", off?.urls == nil else {
                throw ManagerError.invalid("Confirm that sharing is off, then retry the pending replacement.")
            }
            try writeReservation(saved, in: directory)
            status = "Ready to start"
        } else {
            try await provider.verifyManagementAccess(expected)
            let probe = StableSettingsChange.Probe(name: "switchboard-check-\(version.uuidString.lowercased()).\(zone.domain)",
                                                   marker: UUID().uuidString.lowercased(), recordID: nil)
            var change = StableSettingsChange(previous: expected, version: version, provision: nil, probe: probe)
            try change.save(in: directory)
            settingsChange = change
            do {
                change.probe?.recordID = try await provider.createProbe(probe, zone: zone.id)
                try change.save(in: directory)
                settingsChange = change
                try await provider.removeProbe(change.probe ?? probe, zone: zone.id)
            } catch {
                if (try? await provider.removeProbe(change.probe ?? probe, zone: zone.id)) != nil {
                    try StableSettingsChange.finish(in: directory)
                    settingsChange = nil
                }
                throw error
            }
            change.probe = nil
            try change.save(in: directory)
            settingsChange = change
            try await stageCredential(provider.token, service: service)
            try provider.authorization()
            var saved = expected
            saved.managementVersion = version
            try writeReservation(saved, in: directory)
            do {
                try await discardCredential(managementService(expected))
                try StableSettingsChange.finish(in: directory)
                settingsChange = nil
            } catch {
                failure = "Cloudflare token updated. Finish Stable Link cleanup to remove the previous Keychain item."
            }
        }
    }

    func cleanupStableSettings(provider: CloudflareProvider?, expected: CloudflareProvider.Reservation) async throws {
        guard canEditStable, var change = settingsChange, cleanupOwner == expected,
              let directory, let saved = reservation,
              let instance = manager?.publicSharingIPC.capability?.instance else { throw PublicSharingIPCError.interrupted }
        let epoch = policy.epoch
        let current = attempt
        let fence = {
            try self.checkConsent(epoch, instance)
            guard self.attempt == current, self.reservation == saved else { throw PublicSharingIPCError.interrupted }
        }
        let provider = provider?.fenced(fence)
        settingsTaskRunning = true
        busy = true
        defer {
            settingsTaskRunning = false
            if status != "Stopping…" { busy = false }
            objectWillChange.send()
        }
        if let probe = change.probe {
            guard let provider else { throw ManagerError.invalid("Enter a token with DNS Edit access for the temporary record.") }
            _ = try await provider.verify(account: expected.account, zone: expected.zone)
            try await provider.removeProbe(probe, zone: expected.zone)
        }
        if change.provision != nil {
            if change.remoteRetired != true {
                guard let provider, expected.tunnel != saved.tunnel else { throw PublicSharingIPCError.interrupted }
                _ = try await provider.verify(account: expected.account, zone: expected.zone)
                try await provider.retireReservation(expected, ca: directory.appendingPathComponent("origin-ca.pem"))
                try fence()
                change.remoteRetired = true
                try change.save(in: directory)
                settingsChange = change
            }
            try await discardCredential(connectorService(expected))
        }
        try fence()
        if change.version == saved.managementVersion {
            try await discardCredential(managementService(expected))
        } else {
            try await discardCredential(managementService(account: expected.account, zone: expected.zone, version: change.version))
        }
        try fence()
        try StableSettingsChange.finish(in: directory)
        settingsChange = nil
        failure = nil
    }

    func autostart(_ mode: PublicSharingMode) -> Bool {
        UserDefaults.standard.bool(forKey: preferencesKey + ":autostart:" + mode.rawValue)
    }

    func setAutostart(_ enabled: Bool, for mode: PublicSharingMode) {
        guard policy.enabled else { return }
        UserDefaults.standard.set(enabled, forKey: preferencesKey + ":autostart:" + mode.rawValue)
        objectWillChange.send()
    }

    func capabilityLost() {
        policy.invalidateVerifiedStart()
        urls = nil
    }

    func updateReadiness() {
        guard let manager else { return }
        objectWillChange.send()
        if manager.publicSharingIPC.capability == nil { urls = nil }
        if !policy.enabled {
            if policy.shutdownPending && recovery == nil { consentRevoked() }
            return
        }
        guard !ownerRetiring, !automaticAttempted, manager.publicSharingIPC.capability != nil else { return }
        automaticAttempted = true
        if let stored = UserDefaults.standard.string(forKey: preferencesKey + ":mode"),
           let value = PublicSharingMode(rawValue: stored) { mode = value }
        if let file = directory?.appendingPathComponent("stable.json"), let data = try? Data(contentsOf: file) {
            reservation = try? JSONDecoder().decode(CloudflareProvider.Reservation.self, from: data)
        }
        if let directory {
            do {
                settingsChange = try StableSettingsChange.load(from: directory)
                settingsJournalUnreadable = false
            } catch {
                settingsJournalUnreadable = true
                failure = "The Cloudflare settings journal needs local recovery."
            }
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
        if policy.automaticEligible, autostart(mode), canStart,
           mode != .stable || reservation?.explicitStartRequired != true { begin(zone: nil, provider: nil, explicit: false) }
    }

    func select(_ destination: PublicSharingMode) async {
        guard policy.enabled, !ownerRetiring, !settingsTaskRunning, destination != mode else { return }
        let consent = policy.epoch
        if canStop, !(await stop()) { return }
        guard policy.enabled, policy.epoch == consent else { return }
        mode = destination
        failure = nil
        UserDefaults.standard.set(mode.rawValue, forKey: preferencesKey + ":mode")
    }

    func regenerateInstant() async {
        guard mode == .instant, urls != nil, await stop() else { return }
        start()
    }

    func rotateStable(provider: CloudflareProvider) {
        guard canRotateStable, let reservation, let manager, let directory else { return }
        let current = attempt
        let consent = policy.epoch
        let instance = manager.publicSharingIPC.capability?.instance
        let provider = provider.fenced { try self.checkConsent(consent, instance) }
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
                rotationNeedsToken = false
                try checkConsent(consent, instance)
                if var pending = try StableRotation.load(from: directory) {
                    try await reconcileRotation(&pending, in: directory, manager: manager)
                    self.reservation = pending.retained
                    try await pending.finish(in: directory, provider: provider)
                    try checkConsent(consent, instance)
                    self.reservation = pending.retained
                    rotationPending = false
                    return
                }
                let ca = directory.appendingPathComponent("origin-ca.pem")
                try await provider.verifyConfiguration(reservation, ca: ca)
                let replacement = try provider.replacement(for: reservation, zone: zone)
                var journal = StableRotation(old: reservation, replacement: replacement)
                try journal.save(in: directory)
                rotationPending = true
                try await provider.setRoutes([reservation, replacement], ca: ca)
                try checkConsent(consent, instance)
                journal.replacement = try await provider.addDNS(replacement)
                try journal.save(in: directory)
                try checkConsent(consent, instance)
                if liveChild != nil {
                    // Probe a fresh hostname only after it resolves, before the proof clock starts.
                    try await manager.sharingPublication(try PublicSharingProof.origin(replacement.origin, mode: .stable),
                                                         Date().addingTimeInterval(60))
                    try checkConsent(consent, instance)
                }
                if let liveChild {
                    let dataPath = manager.settings.dataPath
                    let identity = try await Task.detached { try SharingIdentity.loadOrCreate(dataPath: dataPath, scratch: directory) }.value
                    try checkConsent(consent, instance)
                    let prepared = try await manager.sharingCommand("prepare", mode: .stable,
                        parameters: ["cert": identity.certificate, "key": identity.privateKey])
                    try checkConsent(consent, instance)
                    candidateGeneration = prepared.generation
                    guard let generation = candidateGeneration, prepared.ingressUrl == reservation.ingress,
                          let fingerprint = prepared.fingerprint256, identity.matches(fingerprint: fingerprint) else {
                        throw ManagerError.invalid("The replacement did not use the saved Stable endpoint.")
                    }
                    let staged = try await manager.sharingCommand("stage",
                        parameters: ["generation": generation, "origin": replacement.origin])
                    try checkConsent(consent, instance)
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
                    ) { self.policy.enabled && self.policy.epoch == consent && self.attempt == current && self.child === liveChild && liveChild.isRunning }
                    try checkConsent(consent, instance)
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
                guard policy.enabled, policy.epoch == consent, attempt == current else { return }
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
                        self.reservation = pending.retained
                        try await pending.finish(in: directory, provider: provider)
                        rotationPending = false
                    } catch { }
                }
                rotationNeedsToken = true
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
        begin(zone: nil, provider: nil, explicit: true)
    }

    func provision(_ zone: CloudflareProvider.Zone, provider: CloudflareProvider) {
        guard policy.allowsActivation, recovery == nil, !ownerRetiring, mode == .stable, reservation == nil, !canStop,
              manager?.publicSharingIPC.capability?.modes.contains(.stable) == true else { return }
        begin(zone: zone, provider: provider, explicit: false)
    }

    private func begin(zone: CloudflareProvider.Zone?, provider: CloudflareProvider?, explicit: Bool) {
        guard let manager, let directory else { return }
        let consent = policy.epoch
        let instance = manager.publicSharingIPC.capability?.instance
        let provider = provider?.fenced { try self.checkConsent(consent, instance) }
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
                // Keep launch intent until shutdown has established both exits.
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
                try checkConsent(consent, instance)
                guard let instance else { throw PublicSharingIPCError.unavailable }
                try policy.protectIngress(instance: instance, owner: manager.sharingCoreIdentity)
                if selected == .stable, zone == nil, let reservation {
                    // A Stable hostname can be seconds old after setup; probe only once it resolves.
                    status = "Waiting for public DNS…"
                    try await manager.sharingPublication(try PublicSharingProof.origin(reservation.origin, mode: .stable),
                                                         Date().addingTimeInterval(60))
                    try checkConsent(consent, instance)
                }
                // Keychain may wait on an access prompt; keep the main actor free for status updates.
                let load = loadIdentity, dataPath = manager.settings.dataPath
                let identity = try await Task.detached { try load(dataPath, run) }.value
                try checkConsent(consent, instance)
                let ca = directory.appendingPathComponent("origin-ca.pem")
                try identity.certificate.write(to: ca, atomically: true, encoding: .utf8)
                let prepared = try await manager.sharingCommand("prepare", mode: selected,
                    parameters: ["cert": identity.certificate, "key": identity.privateKey])
                try checkConsent(consent, instance)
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
                        let (candidate, connector) = try await provider.reserve(provision, ca: ca)
                        try checkConsent(consent, instance)
                        var saved = candidate
                        guard let version = UUID(uuidString: String(provision.name.dropFirst("switchboard-".count))) else {
                            throw PublicSharingIPCError.interrupted
                        }
                        saved.managementVersion = version
                        saved.connectorScoped = true
                        saved.explicitStartRequired = true
                        try await stageCredential(provider.token, service: managementService(account: zone.account, zone: zone.id, version: version))
                        try await stageCredential(connector, service: connectorService(saved), connector: true)
                        try checkConsent(consent, instance)
                        let off = try await manager.sharingCommand("stop")
                        try checkConsent(consent, instance)
                        guard off.state == "off", off.urls == nil else { throw PublicSharingIPCError.rejected }
                        policy.shutdownFinished(true)
                        try writeReservation(saved, in: directory)
                        try? StableProvision.finish(in: directory)
                        status = "Ready to start"
                        return
                    }
                    let read = readConnector, service = reservation.map(connectorService) ?? credentialService
                    let saved = try await Task.detached { try read(service) }.value
                    try checkConsent(consent, instance)
                    guard let reservation, reservation.ingress == target, let connector = saved else {
                        throw ManagerError.invalid("Stable Link needs its saved endpoint and connector credential. Check local recovery.")
                    }
                    token = connector
                    stableOrigin = try PublicSharingProof.origin(reservation.origin, mode: .stable)
                }
                try checkConsent(consent, instance)
                guard let helper else { throw PublicSharingIPCError.interrupted }
                status = "Starting link…"
                try policy.recordLaunch(run)
                let owned = try CloudflaredConnector(helper: helper, directory: run, ingress: ingress, ca: ca, token: token)
                attach(owned)
                status = "Waiting for public address…"
                var origin = stableOrigin
                for _ in 0..<150 {
                    if origin != nil || owned.hasExitDetails || owned.invalidAnnouncement { break }
                    origin = owned.origin
                    if origin == nil { try await Task.sleep(for: .milliseconds(200)) }
                }
                guard let origin, owned.isRunning, !owned.invalidAnnouncement else {
                    throw ManagerError.invalid(owned.failureMessage ?? "The Cloudflare helper did not announce a valid address.")
                }
                if selected == .instant {
                    let digest = SHA256.hash(data: Data(origin.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
                    let history = directory.appendingPathComponent("instant-hosts")
                    var used = Set((try? String(contentsOf: history, encoding: .utf8))?.split(separator: "\n").map(String.init) ?? [])
                    guard used.insert(digest).inserted else {
                        throw ManagerError.invalid("Cloudflare reused a retired Instant Link address.")
                    }
                    try used.sorted().joined(separator: "\n").write(to: history, atomically: true, encoding: .utf8)
                    // The prepared generation expires; leave time to stage before it does.
                    status = "Waiting for public DNS…"
                    let expiry = prepared.expiresAt.map { Date(timeIntervalSince1970: $0 / 1000) } ?? Date().addingTimeInterval(60)
                    try await manager.sharingPublication(origin, expiry.addingTimeInterval(-10))
                    try checkConsent(consent, instance)
                    guard owned.isRunning, !owned.invalidAnnouncement else {
                        throw ManagerError.invalid("The Cloudflare helper stopped before its address was published.")
                    }
                }
                let staged = try await manager.sharingCommand("stage", parameters: ["generation": generation, "origin": origin.absoluteString])
                try checkConsent(consent, instance)
                status = "Checking public access…"
                let verified = try await manager.verifySharingCandidate(origin: origin, mode: selected, generation: generation, staged: staged) {
                    self.policy.enabled && self.policy.epoch == consent && self.attempt == current && self.child === owned && owned.isRunning && !owned.invalidAnnouncement
                }
                try checkConsent(consent, instance)
                guard attempt == current, !Task.isCancelled else { return }
                activeGeneration = generation
                urls = verified
                status = "Online"
                if explicit {
                    if selected == .stable, var saved = reservation, saved.explicitStartRequired == true {
                        saved.explicitStartRequired = nil
                        try writeReservation(saved, in: directory)
                    }
                    policy.verifiedStart(epoch: consent)
                }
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
                guard policy.enabled, self.attempt == current, child === owned, owned.isRunning else { return }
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
        operation?.cancel(); operation = nil
        health?.cancel(); health = nil
        policy.invalidateVerifiedStart()
        urls = nil; activeGeneration = nil; status = "Stopping…"; busy = true
        child?.onExit = nil
        child?.close()
        let expected = policy.record.ingressInstance
        let owner = policy.record.ingressOwner
        let currentInstance = manager.publicSharingIPC.capability?.instance
        async let reply = try? manager.sharingCommand("stop")
        let liveExit = await child?.waitForExit() ?? true
        var connectorsExited = liveExit
        let helperRoot = URL(fileURLWithPath: manager.settings.statePath).appendingPathComponent("cloudflared")
        var runs = Set(policy.record.launches)
        if legacyRecoveryRequested, let children = try? FileManager.default.contentsOfDirectory(at: helperRoot, includingPropertiesForKeys: [.isDirectoryKey]) {
            for run in children where (try? run.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                // Ignore the installed binary/cache, which are not per-run directories.
                if FileManager.default.fileExists(atPath: run.appendingPathComponent("config.yml").path) ||
                   FileManager.default.fileExists(atPath: ConnectorOwnership.file(run).path) { runs.insert(run.path) }
            }
        }
        for path in runs {
            let run = URL(fileURLWithPath: path)
            if !FileManager.default.fileExists(atPath: ConnectorOwnership.file(run).path) {
                // Legacy launch: recover by the exact installation run path, then
                // persist creation identities before signalling either process.
                do { try ConnectorOwnership().save(run) } catch { connectorsExited = false; continue }
            }
            if !(await ConnectorOwnership.recover(run)) { connectorsExited = false }
        }
        let off = await reply
        let acknowledged = !policy.record.ingressUnresolved && off?.state == "off" && off?.urls == nil && currentInstance != nil &&
            manager.publicSharingIPC.capability?.instance == currentInstance &&
            (expected.map { currentInstance == $0 } ??
             owner.map { manager.sharingCoreIdentity == $0 } ?? true)
        let noIngressLaunched = expected == nil && owner == nil && !policy.record.ingressUnresolved
        let ingressRetired = acknowledged || owner?.exited == true || noIngressLaunched
        guard attempt == stopped else { return false }
        if connectorsExited {
            legacyRecoveryRequested = false
            child = nil
            for path in runs { try? FileManager.default.removeItem(atPath: path) }
        }
        unconfirmedRetirement = !ingressRetired || !connectorsExited
        busy = false
        status = unconfirmedRetirement ? "Stop could not be confirmed" : "Off"
        policy.shutdownFinished(!unconfirmedRetirement)
        return !unconfirmedRetirement
    }

    func attach(_ owned: CloudflaredConnector) {
        let current = attempt
        child = owned
        owned.onExit = { [weak self, weak owned] in
            guard let self, let owned, self.child === owned, self.attempt == current else { return }
            let message = owned.failureMessage ?? "The Cloudflare helper exited."
            Task {
                guard self.child === owned, self.attempt == current else { return }
                _ = await self.stop()
                self.failure = message
            }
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
        attempt = UUID(); operation?.cancel(); health?.cancel(); health = nil
        urls = nil; activeGeneration = nil
        child?.close()
        if policy.record.ingressInstance != nil || child != nil {
            policy.shutdownStarted()
            guard recovery == nil else { return }
            ownerRetiring = true
            recovery = Task { [weak self] in
                guard let self else { return }
                let confirmed = await self.stop()
                if self.policy.stopping { self.policy.shutdownFinished(confirmed) }
                self.ownerRetiring = false
                self.recovery = nil
                self.updateReadiness()
            }
        }
    }
}
