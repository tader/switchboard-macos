import AppKit
import SwiftUI

@MainActor func announceSharing(_ message: String) {
    NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                         userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
}

struct StableCloudflareEditor: View {
    private enum Field: Hashable { case account, zone, token, back }
    @ObservedObject var session: SharingSession
    let saved: CloudflareProvider.Reservation
    let finished: (String?) -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var field: Field?
    @State private var account = ""
    @State private var zone = ""
    @State private var token = ""
    @State private var verified: CloudflareProvider.Zone?
    @State private var epoch = UUID()
    @State private var savedTokenAvailable = false
    @State private var progress: String?
    @State private var error: String?

    private var replacing: Bool { account.lowercased() != saved.account || zone.lowercased() != saved.zone }
    private var pending: StableProvision? { session.settingsChange?.provision }
    private var address: String { URL(string: saved.origin)?.host ?? saved.origin }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(verified == nil ? "Edit Cloudflare Settings" : "Replace Stable Link?").font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Current address")
                    Text(address).textSelection(.enabled)
                    if let verified {
                        Text("Switchboard will reserve a new address in \(verified.domain). Update bookmarks and clients that use \(address).")
                        Text("The new address stays off until you select Start. Your automatic start preference is saved.")
                        if !session.canReplaceStable, progress == nil {
                            Text("Stop sharing before replacing the Stable Link.")
                            Button("Stop Sharing") {
                                run("Stopping sharing…") {
                                    guard await session.stop(), session.consentEpoch == epoch else {
                                        throw ManagerError.invalid("Stop could not be confirmed. Retry Stop Sharing before replacing the link.")
                                    }
                                }
                            }
                            .disabled(session.busy)
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Account ID")
                            TextField("Account ID", text: $account).labelsHidden()
                                .accessibilityLabel("Account ID").focused($field, equals: .account)
                            Text("Zone ID")
                            TextField("Zone ID", text: $zone).labelsHidden()
                                .accessibilityLabel("Zone ID").focused($field, equals: .zone)
                            Text("Cloudflare API token")
                            SecureField("Cloudflare API token", text: $token).labelsHidden()
                                .accessibilityLabel("Cloudflare API token").focused($field, equals: .token)
                        }
                        .disabled(progress != nil)
                        Text("Switchboard saves the management token in this Mac’s Keychain.")
                        if !replacing {
                            if savedTokenAvailable { Text("Leave blank to keep the saved token.") }
                            Text("Saving creates and removes a temporary DNS record to check write access.")
                        }
                        if let pending {
                            Text("Resume the pending replacement in \(pending.domain) with a token for that account and zone.")
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            }
            .frame(height: 240)
            if let progress { ProgressView(progress).controlSize(.small) }
            if let error { Label(error, systemImage: "exclamationmark.triangle").fixedSize(horizontal: false, vertical: true) }
            HStack {
                Button(verified == nil ? "Cancel" : "Back") {
                    if verified == nil { dismiss() }
                    else { verified = nil; error = nil; field = .account }
                }
                .keyboardShortcut(.cancelAction)
                .focused($field, equals: .back)
                Spacer()
                if let verified {
                    Button("Replace Stable Link") {
                        let provider = CloudflareProvider(token: token)
                        run("Reserving a new address…") {
                            try await session.saveStableSettings(verified, provider: provider, expected: saved, epoch: epoch)
                            if let credential = try? await session.managementToken(for: saved) {
                                try? await session.cleanupStableSettings(provider: CloudflareProvider(token: credential), expected: saved)
                            }
                            finished("New Stable Link reserved. Ready to start.")
                            dismiss()
                        }
                    }
                    .disabled(!session.canReplaceStable)
                } else {
                    Button(replacing ? "Verify Domain" : "Save Changes", action: submit)
                        .keyboardShortcut(.defaultAction)
                        .disabled(token.isEmpty || !session.canEditStable || session.cleanupOwner != nil)
                }
            }
            .disabled(progress != nil)
        }
        .padding(24)
        .frame(width: 420)
        .interactiveDismissDisabled(progress != nil)
        .onAppear {
            account = pending?.account ?? saved.account
            zone = pending?.zone ?? saved.zone
            epoch = session.consentEpoch
            field = .account
        }
        .task {
            savedTokenAvailable = (try? await session.managementToken(for: saved)) != nil
        }
        .onChange(of: session.consentEpoch) { _, _ in token = ""; dismiss() }
    }

    private func submit() {
        let account = account.lowercased(), zone = zone.lowercased()
        guard CloudflareProvider.identifier(account) else {
            showError("Enter the 32-character Cloudflare Account ID.")
            field = .account
            return
        }
        guard CloudflareProvider.identifier(zone) else {
            showError("Enter the 32-character Cloudflare Zone ID.")
            field = .zone
            return
        }
        let provider = CloudflareProvider(token: token)
        let replacing = replacing
        run("Checking Cloudflare settings…") {
            let checked = try await session.verifyStableDraft(account: account, zone: zone, provider: provider,
                                                              expected: saved, epoch: epoch)
            if replacing {
                verified = checked
                field = .back
            } else {
                try await session.saveStableSettings(checked, provider: provider, expected: saved, epoch: epoch)
                finished("Cloudflare token updated. Your Stable Link is unchanged.")
                dismiss()
            }
        }
    }

    private func run(_ message: String, action: @escaping @MainActor () async throws -> Void) {
        guard progress == nil else { return }
        progress = message
        error = nil
        announceSharing(message)
        Task {
            defer { progress = nil }
            do { try await action() }
            catch { showError((error as? ManagerError)?.localizedDescription ?? "The Cloudflare request was interrupted. Check your connection and try again.") }
        }
    }

    private func showError(_ message: String) {
        error = message
        announceSharing(message)
    }
}

struct StableSettingsCleanup: View {
    @ObservedObject var session: SharingSession
    let owner: CloudflareProvider.Reservation
    @Environment(\.dismiss) private var dismiss
    @State private var token = ""
    @State private var busy = false
    @State private var needsToken = false
    @State private var error: String?
    @FocusState private var cancelFocused: Bool
    private var needsCloudflare: Bool {
        session.settingsChange?.probe != nil || (session.settingsChange?.provision != nil && session.settingsChange?.remoteRetired != true)
    }
    private var host: String { URL(string: owner.origin)?.host ?? owner.origin }
    private var domain: String { String(host.split(separator: ".").dropFirst().joined(separator: ".")) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Finish Stable Link cleanup").font(.headline)
            if needsCloudflare {
                if session.settingsChange?.provision != nil {
                    Text("Retire the previous Stable Link in \(domain).")
                } else {
                    Text("Remove the temporary DNS record in \(domain).")
                }
                Text("Cloudflare account \(owner.account)\nZone \(owner.zone)").font(.callout).textSelection(.enabled)
                SecureField("Cloudflare API token for \(domain)", text: $token)
                Text(needsToken ? "Enter a token with access to \(domain)." : "Leave blank to try the Keychain token for the previous settings.")
                    .font(.callout)
            } else {
                Text("Remove the unused Cloudflare credential from this Mac’s Keychain.")
            }
            if busy { ProgressView("Cleaning up Stable Link…").controlSize(.small) }
            if let error { Label(error, systemImage: "exclamationmark.triangle") }
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).focused($cancelFocused)
                Spacer()
                Button("Finish cleanup", action: clean)
                    .disabled(needsToken && token.isEmpty)
            }
            .disabled(busy)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(24)
        .frame(width: 420)
        .interactiveDismissDisabled(busy)
        .onAppear { cancelFocused = true }
        .onChange(of: session.consentEpoch) { _, _ in token = ""; dismiss() }
    }

    private func clean() {
        guard !busy else { return }
        busy = true
        error = nil
        announceSharing("Cleaning up Stable Link…")
        Task {
            defer { busy = false }
            do {
                var provider: CloudflareProvider?
                if needsCloudflare {
                    let credential = token.isEmpty ? try await session.managementToken(for: owner) : token
                    guard let credential else { throw ManagerError.invalid("Enter a token with access to \(domain).") }
                    provider = CloudflareProvider(token: credential)
                }
                try await session.cleanupStableSettings(provider: provider, expected: owner)
                token = ""
                announceSharing("Stable Link cleanup finished.")
                dismiss()
            } catch {
                needsToken = needsCloudflare
                let message = (error as? ManagerError)?.localizedDescription ?? "Cleanup was interrupted. Try again."
                self.error = message
                announceSharing(message)
            }
        }
    }
}

struct StableRegenerationSheet: View {
    @ObservedObject var session: SharingSession
    let saved: CloudflareProvider.Reservation
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?
    @State private var reading = false
    private var cleanup: Bool { session.stableCleanupPending }
    private var needsToken: Bool { saved.managementVersion == nil || session.rotationNeedsToken || error != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(cleanup ? "Finish Stable Link cleanup" : "Regenerate Stable Link?").font(.headline)
            if !cleanup {
                Text("Current address: \(URL(string: saved.origin)?.host ?? saved.origin)")
                Text("Switchboard will create a new address and retire the current one. Update bookmarks and clients that use it.")
            }
            if let error { Text(error) }
            StableRotationControls(confirmTitle: cleanup ? "Finish cleanup" : "Regenerate Stable Link",
                                   requiresToken: needsToken, enabled: !reading && session.canRotateStable,
                                   cancel: { if !reading { dismiss() } }, confirm: submit)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(24)
        .frame(width: 420)
        .interactiveDismissDisabled(reading)
        .onChange(of: session.consentEpoch) { _, _ in dismiss() }
    }

    private func submit(_ token: String) {
        guard !reading else { return }
        reading = true
        let epoch = session.consentEpoch
        Task {
            defer { reading = false }
            do {
                let credential = token.isEmpty ? try await session.managementToken(for: saved) : token
                guard let credential else { throw ManagerError.invalid("Enter a Cloudflare token for the saved account and zone.") }
                guard epoch == session.consentEpoch, session.reservation == saved else { throw PublicSharingIPCError.interrupted }
                session.rotateStable(provider: CloudflareProvider(token: credential))
                dismiss()
            } catch {
                let message = (error as? ManagerError)?.localizedDescription ?? "Regeneration was interrupted. Try again."
                self.error = message
                announceSharing(message)
            }
        }
    }
}
