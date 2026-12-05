import AppKit
import SwiftUI

struct ExperimentalSettings: View {
    @ObservedObject var policy: ExperimentalPolicy
    var focused: Binding<Bool>
    private var feedback: String {
        [policy.stopping ? "Stopping public sharing…" : policy.shutdownPending ? "Switchboard couldn’t confirm that public access has stopped. It may still be reachable." : policy.stopped ? "Public sharing stopped." : "",
         policy.savingFailed ? "Switchboard couldn’t save your preference. Experimental features are off." : policy.message ?? ""].joined(separator: " ")
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ExperimentalFeaturesToggle(isOn: Binding(get: { policy.enabled }, set: { policy.setEnabled($0) }),
                                       focused: focused, enabled: policy.enabled || policy.canEnable)
            Text("Show features that are still in development. Turning this off stops Public Sharing.")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            if policy.savingFailed && !policy.enabled {
                Text("Switchboard couldn’t save your preference. Experimental features are off.")
                Button("Retry saving") { policy.saveOff(); focused.wrappedValue = true }
            }
            if policy.stopping { Text("Stopping public sharing…") }
            else if policy.shutdownPending {
                Text("Switchboard couldn’t confirm that public access has stopped. It may still be reachable.")
                Button("Retry stopping public access") { policy.onDisable?(); focused.wrappedValue = true }
            } else if policy.stopped { Text("Public sharing stopped.") }
            if !policy.enabled {
                if policy.savingFailed && policy.shutdownPending {
                    Text("Finish saving your preference and stopping public access before turning experimental features back on.")
                } else if policy.savingFailed {
                    Text("Save your preference before turning experimental features back on.")
                } else if policy.shutdownPending {
                    Text("Confirm that public sharing has stopped before turning experimental features back on.")
                }
                if policy.interrupted {
                    Text("Switchboard didn’t finish its last session. Turn on experimental features again to use Public Sharing.")
                }
            }
            if let message = policy.message { Text(message) }
        }
        .fixedSize(horizontal: false, vertical: true)
        .onChange(of: feedback) { _, value in
            NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                userInfo: [.announcement: value, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        }
    }
}

/// A native checkbox can accept explicit keyboard focus even when system-wide keyboard navigation is off.
struct ExperimentalFeaturesToggle: NSViewRepresentable {
    @Binding var isOn: Bool
    @Binding var focused: Bool
    var enabled: Bool
    @Environment(\.isEnabled) private var environmentEnabled

    func makeNSView(context: Context) -> Checkbox { Checkbox() }

    func updateNSView(_ button: Checkbox, context: Context) {
        button.state = isOn ? .on : .off
        button.isEnabled = enabled && environmentEnabled
        button.changed = { isOn = $0 }
        button.focusChanged = { focused = $0 }
        button.requestFocus(focused)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Checkbox, context: Context) -> CGSize? {
        nsView.intrinsicContentSize
    }

    static func dismantleNSView(_ button: Checkbox, coordinator: ()) {
        button.requestFocus(false)
        button.focusChanged = nil
        NotificationCenter.default.removeObserver(button)
    }

    final class Checkbox: NSButton {
        var changed: ((Bool) -> Void)?
        var focusChanged: ((Bool) -> Void)?
        private var requestedFocus = false
        private var pendingFocus = false
        override var acceptsFirstResponder: Bool { isEnabled }

        init() {
            super.init(frame: .zero)
            setButtonType(.switch)
            title = "Enable experimental features"
            font = .systemFont(ofSize: NSFont.systemFontSize)
            focusRingType = .exterior
            target = self; action = #selector(toggled)
            setAccessibilityElement(true)
            setAccessibilityRole(.checkBox)
            setAccessibilityLabel(title)
            setAccessibilityIdentifier("experimental-features-toggle")
            setAccessibilityHelp("Show features that are still in development. Turning this off stops Public Sharing.")
        }

        required init?(coder: NSCoder) { nil }
        @objc private func toggled() { changed?(state == .on) }

        override func keyDown(with event: NSEvent) {
            if isActivationKey(event) {
                if isEnabled && !event.isARepeat { performClick(nil) }
            } else { super.keyDown(with: event) }
        }

        override func keyUp(with event: NSEvent) {
            if !isActivationKey(event) { super.keyUp(with: event) }
        }

        private func isActivationKey(_ event: NSEvent) -> Bool {
            event.keyCode == 49 && event.modifierFlags.intersection([.command, .control, .option]).isEmpty
        }

        func requestFocus(_ value: Bool) {
            if value && !requestedFocus { pendingFocus = true }
            if !value { pendingFocus = false }
            requestedFocus = value
            if pendingFocus { scheduleFocus() }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
            if let window {
                NotificationCenter.default.addObserver(self, selector: #selector(scheduleFocus),
                                                       name: NSWindow.didBecomeKeyNotification, object: window)
                scheduleFocus()
            }
        }

        @objc private func scheduleFocus() {
            // Apply after SwiftUI has attached and updated the native control.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.pendingFocus, self.isEnabled,
                      let window = self.window, window.isKeyWindow else { return }
                guard window.makeFirstResponder(self) else { return }
                self.pendingFocus = false
                NSAccessibility.post(element: self, notification: .focusedUIElementChanged)
            }
        }

        override func becomeFirstResponder() -> Bool {
            let accepted = super.becomeFirstResponder()
            if accepted { reportFocus(true) }
            return accepted
        }

        override func resignFirstResponder() -> Bool {
            let accepted = super.resignFirstResponder()
            if accepted { reportFocus(false) }
            return accepted
        }

        private func reportFocus(_ value: Bool) {
            DispatchQueue.main.async { [weak self] in
                guard let self, (self.window?.firstResponder === self) == value else { return }
                self.focusChanged?(value)
            }
        }
    }
}
