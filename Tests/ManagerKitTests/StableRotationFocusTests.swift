import AppKit
import ApplicationServices
import SwiftUI
import XCTest
@testable import ManagerKit

final class StableRotationFocusTests: XCTestCase {
    @MainActor func testKeyboardFocusEntersOnCancelAndReturnsAfterEscape() async throws {
        try XCTSkipUnless(AXIsProcessTrusted(), "The fixture requires macOS Accessibility access.")
        let app = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let storage = root.appendingPathComponent(".public-sharing")
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let reservation = CloudflareProvider.Reservation(zone: "", account: "", tunnel: "", dnsRecord: "",
            origin: "https://stable.example.com", ingress: "https://127.0.0.1:1234")
        try JSONEncoder().encode(reservation).write(to: storage.appendingPathComponent("stable.json"))
        let manager = Manager(settingsURL: root.appendingPathComponent("settings.json"))
        manager.settings.dataPath = root.path
        manager.publicSharingIPC.update(status: [
            "ready": true, "lifecycle": "open", "sharingBridge": ["protocol": 2, "priorityStop": true],
            "sharing": ["protocol": 2, "priorityStop": true, "ingress": "loopback-tls",
                        "proof": "manager-https-v2", "instance": "fixture", "modes": ["stable"]]
        ])
        let session = manager.sharingSession
        session.updateReadiness()
        await session.select(.stable)
        defer { UserDefaults.standard.removeObject(forKey: "public-sharing:" + storage.path + ":mode") }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 480),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: PublicSharingSettings(session: session).padding(20))
        _ = app.setActivationPolicy(.accessory)
        app.activate()
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }

        func focusedLabel() async -> String? {
            await Task.detached {
                let application = AXUIElementCreateApplication(getpid())
                AXUIElementSetMessagingTimeout(application, 0.5)
                var value: CFTypeRef?
                guard AXUIElementCopyAttributeValue(application, kAXFocusedUIElementAttribute as CFString, &value) == .success,
                      let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
                let element = value as! AXUIElement
                for attribute in [kAXTitleAttribute, kAXDescriptionAttribute] {
                    var label: CFTypeRef?
                    if AXUIElementCopyAttributeValue(element, attribute as CFString, &label) == .success,
                       let text = label as? String, !text.isEmpty { return text }
                }
                return nil
            }.value
        }
        func press(_ character: String, keyCode: UInt16, in window: NSWindow) throws {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                let event = try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [],
                    timestamp: 0, windowNumber: window.windowNumber, context: nil,
                    characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: keyCode))
                window.sendEvent(event)
            }
        }
        try await Task.sleep(for: .milliseconds(200))
        try XCTSkipUnless(window.isKeyWindow, "The fixture requires an active macOS desktop session.")
        for _ in 0..<12 {
            if await focusedLabel() == "Regenerate Stable Link" { break }
            try press("\t", keyCode: 48, in: window)
            try await Task.sleep(for: .milliseconds(30))
        }
        let trigger = await focusedLabel()
        XCTAssertEqual(trigger, "Regenerate Stable Link")
        try press(" ", keyCode: 49, in: window)
        try await Task.sleep(for: .milliseconds(400))
        let sheet = try XCTUnwrap(window.attachedSheet)
        let initial = await focusedLabel()
        XCTAssertEqual(initial, "Cancel")
        try press("\u{1b}", keyCode: 53, in: sheet)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertNil(window.attachedSheet)
        let restored = await focusedLabel()
        XCTAssertEqual(restored, "Regenerate Stable Link")
    }
}
