import AppKit
import SwiftUI

struct PublicSharingSettings: View {
    @ObservedObject var session: SharingSession
    @Environment(\.openURL) private var openURL
    @State private var destination: PublicSharingMode?
    @State private var switchPrompt = false
    @State private var regeneratePrompt = false
    @State private var stableRotationPrompt = false
    @FocusState private var rotationTriggerFocused: Bool
    @State private var account = ""
    @State private var zone = ""
    @State private var token = ""
    @State private var plan: CloudflareProvider.Zone?
    @State private var verifying = false
    @State private var setupFailure: String?
    @State private var copied: String?

    private var mode: PublicSharingMode { session.mode }
    private var reservedURL: URL? {
        guard let origin = session.reservation?.origin else { return nil }
        return try? PublicSharingProof.origin(origin, mode: .stable)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Public Sharing").font(.headline)
                    .accessibilityLabel("Public Sharing, experimental")
                Label { Text("Experimental") } icon: { Image(nsImage: ExperimentalIcon.image).accessibilityHidden(true) }
                    .labelStyle(.titleAndIcon)
                    .accessibilityElement(children: .ignore).accessibilityLabel("Experimental")
            }
            if session.waitingForExplicitStart {
                Text("Select Start to share. Saved automatic start settings resume after sharing starts successfully.")
                    .font(.callout)
            }
            if session.eligibilitySaveFailed {
                Text("Public sharing started. Automatic start will stay off until Switchboard can save your preference.")
                Button("Retry saving") { session.retryEligibility() }
            }
            Picker("Sharing mode", selection: Binding(get: { mode }, set: { value in
                destination = value
                switchPrompt = value != mode
            })) {
                Text("Instant Link").tag(PublicSharingMode.instant)
                Text("Stable Link").tag(PublicSharingMode.stable)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("public-sharing-mode")
            Link(destination: URL(string: "https://www.macstories.net/stories/macremote-connect-any-agent-to-your-macs-tools-now-free-and-open-source/")!) {
                Text("Switchboard’s Cloudflare tunnel support was inspired by Federico Viticci’s \(Text("MacRemote").foregroundStyle(Color(nsColor: .linkColor))).")
            }
            .buttonStyle(.plain)
            .font(.callout)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            if mode == .instant {
                Text("Start in seconds without a Cloudflare account. Every fresh tunnel gets a new URL, including after stopping or rebooting.")
            } else {
                Text("Use your Cloudflare account and a Cloudflare-managed domain. Your hostname stays the same when you restart.")
                if let saved = session.reservation {
                    if let reservedURL {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Reserved address")
                            linkActions(reservedURL, label: "Stable Link") {
                                session.consentEnabled && self.reservedURL == reservedURL
                            }
                            if copied == "Stable Link" {
                                Text("Copied Stable Link").font(.callout)
                            }
                        }
                    } else {
                        Text("Reserved hostname: \(URL(string: saved.origin)?.host ?? saved.origin)")
                            .textSelection(.enabled)
                    }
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
                        rotationTriggerFocused = session.canRotateStable
                    }) {
                        VStack(alignment: .leading, spacing: 12) {
                            Text(session.stableCleanupPending ? "Finish Stable Link cleanup" : "Regenerate Stable Link")
                                .font(.headline)
                            if !session.stableCleanupPending {
                                Text("Switchboard reserves a replacement hostname and retires the old route. Update any bookmarks or clients that use the old hostname.")
                            }
                            StableRotationControls(
                                confirmTitle: session.stableCleanupPending ? "Finish cleanup" : "Regenerate",
                                cancel: { stableRotationPrompt = false },
                                confirm: { token in
                                    session.rotateStable(provider: CloudflareProvider(token: token))
                                    stableRotationPrompt = false
                                }
                            )
                            .fixedSize(horizontal: false, vertical: true)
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
            if session.status == "Checking public access…" {
                Text("Reaching the public address can take up to 45 seconds. Checking API settings and stopping the helper can add time. Stop cancels the check.")
                    .font(.callout)
            }
            if let failure = session.failure {
                Label(failure, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.primary)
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
                if let copied, copied != "Stable Link" { Text("Copied \(copied)").font(.callout) }
            }
        }
        .onChange(of: mode) { _, _ in plan = nil; token = ""; copied = nil }
        .onChange(of: session.status) { _, _ in copied = nil }
        .onChange(of: reservedURL) { _, _ in
            if copied == "Stable Link" { copied = nil }
        }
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
                let epoch = session.consentEpoch
                Task {
                    defer { verifying = false }
                    do {
                        let verified = try await provider.verify(account: account, zone: zone)
                        guard session.consentEnabled, session.consentEpoch == epoch else { return }
                        plan = verified
                    }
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

    private func endpoint(_ label: String, _ address: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
            if let url = URL(string: address) {
                linkActions(url, label: label) {
                    session.consentEnabled && session.urls != nil
                }
            }
        }
    }

    private func linkActions(_ url: URL, label: String, canCopy: @escaping () -> Bool) -> some View {
        func copyLink() {
            guard canCopy(), Self.copy(url.absoluteString, to: .general) else { return }
            copied = label
            NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                userInfo: [.announcement: "Copied \(label)", .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        }

        return HStack(alignment: .top, spacing: 8) {
            Button {
                openURL(url)
            } label: {
                Text(url.absoluteString)
                    .underline()
                    .foregroundStyle(Color(nsColor: .linkColor))
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .buttonStyle(.plain)
            .accessibilityRemoveTraits(.isButton)
            .accessibilityAddTraits(.isLink)
            .onKeyPress(keys: [.space, .return], phases: .down) { _ in
                openURL(url)
                return .handled
            }
            .help(url.absoluteString)
            .layoutPriority(1)
            Spacer(minLength: 0)
            Button("Copy", action: copyLink)
                .onKeyPress(keys: [.space, .return], phases: .down) { _ in
                    copyLink()
                    return .handled
                }
                .accessibilityLabel("Copy \(label)")
                .fixedSize()
        }
    }

    @MainActor static func copy(_ url: String, to pasteboard: NSPasteboard) -> Bool {
        pasteboard.clearContents()
        return pasteboard.setString(url, forType: .string)
    }
}


/// Keep the entire form in one AppKit key-view loop.
struct StableRotationControls: NSViewRepresentable {
    let confirmTitle: String
    let cancel: () -> Void
    let confirm: (String) -> Void

    func makeNSView(context: Context) -> Form { Form() }

    func updateNSView(_ form: Form, context: Context) {
        form.cancel = cancel
        form.confirm = confirm
        form.confirmButton.title = confirmTitle
    }

    final class FocusButton: NSButton {
        override var acceptsFirstResponder: Bool { isEnabled }
        var traverse: ((Bool) -> Void)?

        override func keyDown(with event: NSEvent) {
            if event.keyCode == 48, let traverse {
                traverse(event.modifierFlags.contains(.shift))
            } else {
                super.keyDown(with: event)
            }
        }
    }

    final class Form: NSStackView, NSTextFieldDelegate {
        let cancelButton = FocusButton(title: "Cancel", target: nil, action: nil)
        let tokenField = NSSecureTextField()
        let confirmButton = FocusButton(title: "Regenerate", target: nil, action: nil)
        var cancel: (() -> Void)?
        var confirm: ((String) -> Void)?
        private var focused = false

        init() {
            super.init(frame: .zero)
            orientation = .vertical
            alignment = .leading
            spacing = 12

            tokenField.placeholderString = "Cloudflare API token"
            tokenField.setAccessibilityLabel("Cloudflare API token")
            tokenField.delegate = self
            tokenField.cell?.sendsActionOnEndEditing = false
            addArrangedSubview(tokenField)
            tokenField.widthAnchor.constraint(equalTo: widthAnchor).isActive = true

            cancelButton.bezelStyle = .rounded
            cancelButton.keyEquivalent = "\u{1b}"
            cancelButton.keyEquivalentModifierMask = []
            cancelButton.target = self
            cancelButton.action = #selector(dismiss)
            confirmButton.bezelStyle = .rounded
            confirmButton.keyEquivalent = "\r"
            confirmButton.keyEquivalentModifierMask = []
            confirmButton.target = self
            confirmButton.action = #selector(submit)
            confirmButton.isEnabled = false
            cancelButton.traverse = { [weak self] backwards in
                guard let self else { return }
                self.moveFocus(to: backwards && self.confirmButton.isEnabled ? self.confirmButton : self.tokenField)
            }
            confirmButton.traverse = { [weak self] backwards in
                guard let self else { return }
                self.moveFocus(to: backwards ? self.tokenField : self.cancelButton)
            }

            let spacer = NSView()
            spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
            let actions = NSStackView(views: [cancelButton, spacer, confirmButton])
            actions.orientation = .horizontal
            actions.spacing = 8
            addArrangedSubview(actions)
            actions.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
            connectKeyViews()
        }

        required init?(coder: NSCoder) { nil }

        func connectKeyViews() {
            cancelButton.nextKeyView = tokenField
            tokenField.nextKeyView = confirmButton
            confirmButton.nextKeyView = cancelButton
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            focused = false
            NotificationCenter.default.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
            guard let window else { return }
            window.initialFirstResponder = cancelButton
            NotificationCenter.default.addObserver(self, selector: #selector(windowBecameKey),
                                                   name: NSWindow.didBecomeKeyNotification, object: window)
            if window.isKeyWindow { windowBecameKey() }
        }

        @objc private func windowBecameKey() {
            Task { @MainActor [weak self] in
                guard let self, !self.focused, let window = self.window, window.isKeyWindow else { return }
                window.autorecalculatesKeyViewLoop = false
                self.connectKeyViews()
                guard window.makeFirstResponder(self.cancelButton) else { return }
                self.focused = true
                NSAccessibility.post(element: self.cancelButton, notification: .focusedUIElementChanged)
            }
        }

        private func moveFocus(to control: NSControl) {
            guard window?.makeFirstResponder(control) == true else { return }
            NSAccessibility.post(element: control, notification: .focusedUIElementChanged)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            switch command {
            case #selector(NSResponder.insertTab(_:)):
                moveFocus(to: confirmButton.isEnabled ? confirmButton : cancelButton)
            case #selector(NSResponder.insertBacktab(_:)):
                moveFocus(to: cancelButton)
            default:
                return false
            }
            return true
        }

        func controlTextDidChange(_ notification: Notification) {
            confirmButton.isEnabled = !tokenField.stringValue.isEmpty
        }

        private func resetToken() {
            tokenField.abortEditing()
            tokenField.stringValue = ""
            confirmButton.isEnabled = false
        }

        @objc private func dismiss() {
            resetToken()
            cancel?()
        }

        @objc private func submit() {
            let token = tokenField.stringValue
            guard !token.isEmpty else { return }
            resetToken()
            confirm?(token)
        }
    }
}
