import AppKit
import SwiftUI

struct ExperimentalSettings: View {
    @ObservedObject var policy: ExperimentalPolicy
    var focused: FocusState<Bool>.Binding
    private var feedback: String {
        [policy.stopping ? "Stopping public sharing…" : policy.shutdownPending ? "Switchboard couldn’t confirm that public access has stopped. It may still be reachable." : policy.stopped ? "Public sharing stopped." : "",
         policy.savingFailed ? "Switchboard couldn’t save your preference. Experimental features are off." : policy.message ?? ""].joined(separator: " ")
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Enable experimental features", isOn: Binding(get: { policy.enabled }, set: { policy.setEnabled($0) }))
                .focused(focused)
                .disabled(!policy.enabled && !policy.canEnable)
                .accessibilityIdentifier("experimental-features-toggle")
                .accessibilityHint("Show features that are still in development. Turning this off stops Public Sharing.")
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
