import AppKit
import ApplicationServices
import SwiftUI
import XCTest
@testable import ManagerKit

final class StableRotationFocusTests: XCTestCase {
    @MainActor func testNativeFormLinksKeyViewsAndResetsTokenOnCancel() async throws {
        let form = StableRotationControls.Form()
        XCTAssertTrue(form.cancelButton.nextKeyView === form.tokenField)
        XCTAssertTrue(form.tokenField.nextKeyView === form.confirmButton)
        XCTAssertTrue(form.confirmButton.nextKeyView === form.cancelButton)
        XCTAssertTrue(form.cancelButton.previousKeyView === form.confirmButton)
        XCTAssertTrue(form.tokenField.previousKeyView === form.cancelButton)
        XCTAssertTrue(form.confirmButton.previousKeyView === form.tokenField)
        XCTAssertFalse(form.confirmButton.isEnabled)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 140),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.autorecalculatesKeyViewLoop = false
        window.contentView = form
        XCTAssertTrue(window.makeFirstResponder(form.cancelButton))
        func tab(_ button: NSButton, backwards: Bool = false) throws {
            let characters = backwards ? "\u{19}" : "\t"
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: backwards ? .shift : [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: characters, charactersIgnoringModifiers: characters,
                isARepeat: false, keyCode: 48))
            button.keyDown(with: event)
        }
        try tab(form.cancelButton)
        let editor = form.tokenField.currentEditor() as? NSTextView
        XCTAssertNotNil(editor)
        if let editor {
            XCTAssertTrue(form.control(form.tokenField, textView: editor,
                                       doCommandBy: #selector(NSResponder.insertBacktab(_:))))
        }
        XCTAssertTrue(window.firstResponder === form.cancelButton)

        form.tokenField.stringValue = "fixture"
        form.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: form.tokenField))
        XCTAssertTrue(form.confirmButton.isEnabled)
        try tab(form.cancelButton, backwards: true)
        XCTAssertTrue(window.firstResponder === form.confirmButton)
        try tab(form.confirmButton)
        XCTAssertTrue(window.firstResponder === form.cancelButton)
        var cancelled = false
        form.cancel = { cancelled = true }
        form.cancelButton.performClick(nil)
        XCTAssertTrue(cancelled)
        XCTAssertTrue(form.tokenField.stringValue.isEmpty)
        XCTAssertFalse(form.confirmButton.isEnabled)
    }

    @MainActor func testKeyboardFocusEntersOnCancelAndReturnsAfterEscape() async throws {
        try await exerciseStableSheet(triggerName: "Regenerate Stable Link…", verifyRegenerationForm: true)
    }

    @MainActor func testEditReopensWithSpaceAndReturnAfterEscape() async throws {
        try await exerciseStableSheet(triggerName: "Edit Cloudflare Settings…")
    }

    @MainActor func testCleanupReopensWithSpaceAndReturnAfterEscape() async throws {
        try await exerciseStableSheet(triggerName: "Finish Stable Link cleanup", pendingCleanup: true)
    }

    @MainActor private func exerciseStableSheet(triggerName: String, pendingCleanup: Bool = false,
                                               verifyRegenerationForm: Bool = false) async throws {
        try XCTSkipUnless(AXIsProcessTrusted(),
                          "Session blocker: the fixture process lacks macOS Accessibility trust.")
        let app = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let storage = root.appendingPathComponent(".public-sharing")
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let reservation = CloudflareProvider.Reservation(zone: "", account: "", tunnel: "", dnsRecord: "",
            origin: "https://stable.example.com", ingress: "https://127.0.0.1:1234")
        try JSONEncoder().encode(reservation).write(to: storage.appendingPathComponent("stable.json"))
        if pendingCleanup {
            try StableSettingsChange(previous: reservation, version: UUID(), provision: nil, probe: nil).save(in: storage)
        }
        let manager = Manager(settingsURL: root.appendingPathComponent("settings.json"))
        manager.settings.dataPath = root.path
        manager.publicSharingIPC.update(status: [
            "ready": true, "lifecycle": "open", "sharingBridge": ["protocol": 2, "priorityStop": true],
            "sharing": ["protocol": 2, "priorityStop": true, "ingress": "loopback-tls",
                        "proof": "manager-https-v2", "instance": "fixture", "modes": ["stable"]]
        ])
        manager.experimentalPolicy.setEnabled(true)
        let session = manager.sharingSession
        session.updateReadiness()
        await session.select(.stable)
        defer { UserDefaults.standard.removeObject(forKey: "public-sharing:" + storage.path + ":mode") }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 480),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: PublicSharingSettings(session: session).padding(20))
        let priorActivationPolicy = app.activationPolicy()
        defer { _ = app.setActivationPolicy(priorActivationPolicy) }
        _ = app.setActivationPolicy(.regular)
        window.orderFront(nil)
        await Task.yield()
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
        func press(_ character: String, keyCode: UInt16, modifiers: NSEvent.ModifierFlags = [], in window: NSWindow) throws {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                let event = try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: modifiers,
                    timestamp: 0, windowNumber: window.windowNumber, context: nil,
                    characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: keyCode))
                app.postEvent(event, atStart: false)
            }
        }
        let activationDeadline = ContinuousClock.now + .seconds(5)
        while (!app.isActive || !window.isKeyWindow), ContinuousClock.now < activationDeadline {
            try await Task.sleep(for: .milliseconds(50))
            if app.isActive, !window.isKeyWindow { window.makeKeyAndOrderFront(nil) }
        }
        try XCTSkipUnless(app.isActive && window.isKeyWindow,
                          "Session blocker: the fixture app did not activate and obtain a key window. Unlock the macOS session and rerun.")

        for openingKey in [nil, (" ", UInt16(49)), ("\r", UInt16(36))] {
            if let openingKey {
                for _ in 0..<12 {
                    if await focusedLabel() == triggerName { break }
                    try press("\t", keyCode: 48, in: window)
                    try await Task.sleep(for: .milliseconds(40))
                }
                let trigger = await focusedLabel()
                XCTAssertEqual(trigger, triggerName)
                try press(openingKey.0, keyCode: openingKey.1, in: window)
            } else {
                let located = await control(named: triggerName)
                let trigger = try XCTUnwrap(located)
                let screen = try XCTUnwrap(NSScreen.screens.first).frame
                let location = window.convertPoint(fromScreen: NSPoint(
                    x: trigger.frame.midX, y: screen.maxY - trigger.frame.midY))
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location,
                        modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                        context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                    app.postEvent(event, atStart: false)
                }
            }
            let sheetDeadline = ContinuousClock.now + .seconds(3)
            while window.attachedSheet?.isKeyWindow != true, ContinuousClock.now < sheetDeadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            let sheet = try XCTUnwrap(window.attachedSheet)
            XCTAssertTrue(sheet.isKeyWindow)
            try await Task.sleep(for: .milliseconds(350))
            if verifyRegenerationForm {
                let initial = await focusedLabel()
                XCTAssertEqual(initial, "Cancel")
                let token = await control(named: "Cloudflare API token")
                XCTAssertEqual(token?.subrole, kAXSecureTextFieldSubrole as String)
                let regenerate = await control(named: "Regenerate Stable Link")
                XCTAssertEqual(regenerate?.enabled, false)
                try press("\t", keyCode: 48, in: sheet)
                try await Task.sleep(for: .milliseconds(100))
                let tokenFocus = await focusedLabel()
                XCTAssertEqual(tokenFocus, "Cloudflare API token")
                try press("\u{19}", keyCode: 48, modifiers: .shift, in: sheet)
                try await Task.sleep(for: .milliseconds(100))
                let backToCancel = await focusedLabel()
                XCTAssertEqual(backToCancel, "Cancel")
                try press("\t", keyCode: 48, in: sheet)
                try await Task.sleep(for: .milliseconds(100))
                try press("x", keyCode: 7, in: sheet)
                try await Task.sleep(for: .milliseconds(100))
                let enabled = await control(named: "Regenerate Stable Link")
                XCTAssertEqual(enabled?.enabled, true)
                try press("\t", keyCode: 48, in: sheet)
                try await Task.sleep(for: .milliseconds(100))
                let confirmFocus = await focusedLabel()
                XCTAssertEqual(confirmFocus, "Regenerate Stable Link")
                try press("\u{19}", keyCode: 48, modifiers: .shift, in: sheet)
                try await Task.sleep(for: .milliseconds(100))
                let backToToken = await focusedLabel()
                XCTAssertEqual(backToToken, "Cloudflare API token")
            }
            try press("\u{1b}", keyCode: 53, in: sheet)
            try await Task.sleep(for: .milliseconds(400))
            XCTAssertNil(window.attachedSheet)
            let restored = await focusedLabel()
            XCTAssertEqual(restored, triggerName)
        }
    }

    private struct Control: Sendable {
        let frame: CGRect
        let subrole: String?
        let enabled: Bool?
    }

    @MainActor private func control(named name: String) async -> Control? {
        await Task.detached {
            func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
                var value: CFTypeRef?
                guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
                return value
            }
            let application = AXUIElementCreateApplication(getpid())
            AXUIElementSetMessagingTimeout(application, 0.5)
            var remaining = value(application, kAXWindowsAttribute) as? [AXUIElement] ?? []
            for _ in 0..<250 {
                guard let element = remaining.popLast() else { return nil }
                let role = value(element, kAXRoleAttribute) as? String
                let names = [kAXTitleAttribute, kAXDescriptionAttribute].compactMap { value(element, $0) as? String }
                if names.contains(name), role == kAXButtonRole || role == kAXTextFieldRole {
                    var point = CGPoint.zero
                    var size = CGSize.zero
                    if let position = value(element, kAXPositionAttribute), CFGetTypeID(position) == AXValueGetTypeID() {
                        AXValueGetValue(position as! AXValue, .cgPoint, &point)
                    }
                    if let bounds = value(element, kAXSizeAttribute), CFGetTypeID(bounds) == AXValueGetTypeID() {
                        AXValueGetValue(bounds as! AXValue, .cgSize, &size)
                    }
                    return Control(frame: CGRect(origin: point, size: size),
                                   subrole: value(element, kAXSubroleAttribute) as? String,
                                   enabled: value(element, kAXEnabledAttribute) as? Bool)
                }
                remaining.append(contentsOf: value(element, kAXChildrenAttribute) as? [AXUIElement] ?? [])
            }
            return nil
        }.value
    }
}
