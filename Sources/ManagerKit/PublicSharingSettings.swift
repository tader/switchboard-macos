import AppKit
import SwiftUI

struct PublicSharingSettings: View {
    @ObservedObject var session: SharingSession
    @State private var destination: PublicSharingMode?
    @State private var switchPrompt = false
    @State private var regeneratePrompt = false
    @State private var stableRotationPrompt = false
    @State private var rotationToken = ""
    @FocusState private var rotationTriggerFocused: Bool
    @State private var account = ""
    @State private var zone = ""
    @State private var token = ""
    @State private var plan: CloudflareProvider.Zone?
    @State private var verifying = false
    @State private var setupFailure: String?
    @State private var copied: String?

    private var mode: PublicSharingMode { session.mode }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Picker("Sharing mode", selection: Binding(get: { mode }, set: { value in
                destination = value
                switchPrompt = value != mode
            })) {
                Text("Instant Link").tag(PublicSharingMode.instant)
                Text("Stable Link").tag(PublicSharingMode.stable)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("public-sharing-mode")
            if mode == .instant {
                Text("Start in seconds without a Cloudflare account. Every fresh tunnel gets a new URL, including after stopping or rebooting.")
            } else {
                Text("Use your Cloudflare account and a Cloudflare-managed domain. Your hostname stays the same when you restart.")
                if let saved = session.reservation {
                    Text("Reserved hostname: \(URL(string: saved.origin)?.host ?? saved.origin)")
                        .textSelection(.enabled)
                    Button(session.stableCleanupPending ? "Finish Stable Link cleanup" : "Regenerate Stable Link",
                           action: showStableRotation)
                    .focusable()
                    .focused($rotationTriggerFocused)
                    .onKeyPress(keys: [.space, .return], phases: .down) { _ in
                        guard session.canRotateStable else { return .ignored }
                        showStableRotation()
                        return .handled
                    }
                    .disabled(!session.canRotateStable)
                    .sheet(isPresented: $stableRotationPrompt, onDismiss: {
                        rotationToken = ""
                        rotationTriggerFocused = session.canRotateStable
                    }) {
                        VStack(alignment: .leading, spacing: 12) {
                            Text(session.stableCleanupPending ? "Finish Stable Link cleanup" : "Regenerate Stable Link")
                                .font(.headline)
                            if !session.stableCleanupPending {
                                Text("Switchboard reserves a replacement hostname and retires the old route. Update any bookmarks or clients that use the old hostname.")
                            }
                            SecureField("Cloudflare API token", text: $rotationToken)
                            HStack {
                                StableRotationCancelButton { stableRotationPrompt = false }
                                    .fixedSize()
                                Spacer()
                                Button(session.stableCleanupPending ? "Finish cleanup" : "Regenerate") {
                                    session.rotateStable(provider: CloudflareProvider(token: rotationToken))
                                    stableRotationPrompt = false
                                }
                                .keyboardShortcut(.defaultAction)
                                .disabled(rotationToken.isEmpty)
                            }
                        }
                        .padding(24)
                        .frame(width: 420)
                    }
                } else {
                    stableSetup
                }
            }

            if session.needsHelper {
                Text("Switchboard will download and verify the Cloudflare helper before starting public sharing.")
                    .font(.callout)
            }
            HStack {
                Text(session.status).accessibilityIdentifier("public-sharing-status")
                Spacer()
                Button("Start") { session.start() }
                    .accessibilityIdentifier("public-sharing-start")
                    .disabled(!session.canStart)
                Button("Stop") { Task { _ = await session.stop() } }
                    .accessibilityIdentifier("public-sharing-stop")
                    .disabled(!session.canStop || session.status == "Stopping…")
            }
            if let failure = session.failure {
                Label(failure, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
            }
            Toggle("Start this mode automatically when Switchboard is ready", isOn: Binding(
                get: { session.autostart(mode) }, set: { session.setAutostart($0, for: mode) }
            ))
            if let urls = session.urls {
                endpoint("Web UI", urls.web)
                endpoint("API base", urls.api)
                if mode == .instant { Text("For live event streams, use Stable Link.").font(.callout) }
                endpoint("MCP endpoint", urls.mcp)
                if mode == .instant {
                    Button("Regenerate Instant Link") { regeneratePrompt = true }
                        .confirmationDialog("Regenerate Instant Link?", isPresented: $regeneratePrompt) {
                            Button("Regenerate and retire old link", role: .destructive) {
                                Task { await session.regenerateInstant() }
                            }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text("The current URL will stop working. Update any bookmarks or clients that use it.")
                        }
                }
                if let copied { Text("Copied \(copied)").font(.callout) }
            }
        }
        .onChange(of: mode) { _, _ in plan = nil; token = ""; copied = nil }
        .onChange(of: session.status) { _, _ in copied = nil }
        .confirmationDialog("Switch public sharing mode?", isPresented: $switchPrompt) {
            Button("Stop and switch") { if let destination { Task { await session.select(destination) } } }
            if let destination, session.autostart(destination) {
                Button("Switch and turn off automatic start") {
                    session.setAutostart(false, for: destination)
                    Task { await session.select(destination) }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Switchboard stops the current link before switching. The selected mode stays off until you start it. \(destination.map { session.autostart($0) } == true ? "Automatic start is saved for the selected mode." : "")")
        }
    }

    private func showStableRotation() {
        rotationToken = ""
        rotationTriggerFocused = false
        stableRotationPrompt = true
    }

    private var stableSetup: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Account ID", text: $account)
            TextField("Zone ID", text: $zone)
            SecureField("Cloudflare API token", text: $token)
                .accessibilityIdentifier("public-sharing-setup-token")
            Text("Use a token with Cloudflare Tunnel Edit for this account and DNS Edit for this zone.")
                .font(.callout)
            if let setupFailure { Text(setupFailure).foregroundStyle(.secondary) }
            Button(verifying ? "Checking domain…" : "Verify domain") {
                verifying = true
                setupFailure = nil
                let provider = CloudflareProvider(token: token)
                let account = account, zone = zone
                Task {
                    defer { verifying = false }
                    do { plan = try await provider.verify(account: account, zone: zone) }
                    catch { setupFailure = error.localizedDescription }
                }
            }
            .disabled(verifying || session.busy || token.isEmpty)
            .confirmationDialog("Create a Stable Link?", isPresented: Binding(
                get: { plan != nil }, set: { if !$0 { plan = nil } }
            ), presenting: plan) { plan in
                Button("Confirm domain") {
                    session.provision(plan, provider: CloudflareProvider(token: token))
                    token = ""
                    self.plan = nil
                }
                Button("Cancel", role: .cancel) { self.plan = nil }
            } message: { plan in
                Text("Switchboard will create a tunnel and DNS record in \(plan.domain).")
            }
        }
    }

    private func endpoint(_ label: String, _ url: String) -> some View {
        LabeledContent(label) {
            Text(url).textSelection(.enabled)
            Button("Copy") {
                guard Self.copy(url, to: .general) else { return }
                copied = label
                NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                    userInfo: [.announcement: "Copied \(label)", .priority: NSAccessibilityPriorityLevel.medium.rawValue])
            }
            .accessibilityLabel("Copy \(label)")
        }
    }

    @MainActor static func copy(_ url: String, to pasteboard: NSPasteboard) -> Bool {
        pasteboard.clearContents()
        return pasteboard.setString(url, forType: .string)
    }
}


/// AppKit establishes the sheet's first responder when its window becomes key.
private struct StableRotationCancelButton: NSViewRepresentable {
    let cancel: () -> Void

    func makeNSView(context: Context) -> CancelButton {
        let button = CancelButton(title: "Cancel", target: nil, action: nil)
        button.bezelStyle = .rounded
        button.keyEquivalent = "\u{1b}"
        button.keyEquivalentModifierMask = []
        button.target = button
        button.action = #selector(CancelButton.dismiss)
        return button
    }

    func updateNSView(_ button: CancelButton, context: Context) {
        button.cancel = cancel
    }

    final class CancelButton: NSButton {
        var cancel: (() -> Void)?
        private var focused = false

        override var acceptsFirstResponder: Bool { true }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            focused = false
            NotificationCenter.default.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
            guard let window else { return }
            window.initialFirstResponder = self
            NotificationCenter.default.addObserver(self, selector: #selector(windowBecameKey),
                                                   name: NSWindow.didBecomeKeyNotification, object: window)
            if window.isKeyWindow { windowBecameKey() }
        }

        @objc private func windowBecameKey() {
            // Let SwiftUI and AppKit finish installing the sheet's responder chain first.
            Task { @MainActor [weak self] in
                guard let self, !self.focused, let window = self.window, window.isKeyWindow,
                      window.makeFirstResponder(self) else { return }
                self.focused = true
                NSAccessibility.post(element: self, notification: .focusedUIElementChanged)
            }
        }

        @objc func dismiss() { cancel?() }
    }
}
