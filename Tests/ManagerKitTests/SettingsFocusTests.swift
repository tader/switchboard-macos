import AppKit
import SwiftUI
import XCTest
@testable import ManagerKit

final class SettingsFocusTests: XCTestCase {
    @MainActor func testExperimentalCheckboxAcceptsExplicitFocusAndNativeActivation() throws {
        _ = NSApplication.shared
        let button = ExperimentalFeaturesToggle.Checkbox()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = button
        XCTAssertTrue(button.acceptsFirstResponder)
        XCTAssertTrue(window.makeFirstResponder(button))
        XCTAssertTrue(window.firstResponder === button)
        XCTAssertEqual(button.accessibilityIdentifier(), "experimental-features-toggle")
        XCTAssertEqual(button.accessibilityRole(), .checkBox)
        var value = false
        button.changed = { value = $0 }
        button.performClick(nil)
        XCTAssertTrue(value)
        // Send only to this fixture control; no system keyboard injection is needed.
        let keyUp = try XCTUnwrap(NSEvent.keyEvent(with: .keyUp, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: " ",
            charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49))
        let keyDown = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: " ",
            charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49))
        button.keyDown(with: keyDown)
        button.keyUp(with: keyUp)
        XCTAssertFalse(value, "Native Space activation must toggle the checkbox")
        button.isEnabled = false
        XCTAssertFalse(button.acceptsFirstResponder)
        button.performClick(nil)
        XCTAssertFalse(value)
    }

    @MainActor func testOptOutFocusAndSpaceInKeySettingsWindow() async throws {
        let app = NSApplication.shared
        let (root, manager, host, window) = try fixture()
        defer { manager.experimentalPolicy.onDisable = nil; try? FileManager.default.removeItem(at: root) }
        let policy = manager.experimentalPolicy
        let editor = manager.settingsEditor
        let previousPolicy = app.activationPolicy()
        defer { window.close(); _ = app.setActivationPolicy(previousPolicy) }
        _ = app.setActivationPolicy(.regular)
        window.makeKeyAndOrderFront(nil); app.activate(ignoringOtherApps: true)
        for _ in 0..<20 {
            if app.isActive && window.isKeyWindow { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        try XCTSkipUnless(app.isActive && window.isKeyWindow, "The native Settings fixture could not acquire an active key window.")

        try await pause()
        let fullPickerWidth = try XCTUnwrap(panePicker(host)).frame.width
        for delayed in [false, true] {
            policy.onDisable = { policy.shutdownStarted(); if !delayed { policy.shutdownFinished(true) } }
            editor.pane = .sharing
            try await pause()
            policy.setEnabled(false)
            try await pause()
            XCTAssertEqual(editor.pane, .advanced)
            let button = try XCTUnwrap(checkbox(host))
            if delayed {
                XCTAssertFalse(button.isEnabled)
                policy.shutdownFinished(true)
                try await pause()
            }
            XCTAssertTrue(button.isEnabled)
            XCTAssertTrue(window.firstResponder === button, "Opt-out must focus the native checkbox after shutdown")
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                app.postEvent(try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [],
                    timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: " ",
                    charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49)), atStart: false)
            }
            try await pause()
            XCTAssertTrue(policy.enabled, "Space must activate the focused checkbox")
            XCTAssertTrue(window.firstResponder === button, "Updating navigation must preserve checkbox focus")
            XCTAssertEqual(editor.pane, .advanced)
            let picker = try XCTUnwrap(panePicker(host))
            XCTAssertEqual(picker.segmentCount, 3)
            XCTAssertEqual(picker.frame.width, fullPickerWidth, accuracy: 1)
        }
    }

    @MainActor func testAbandonedRequestDoesNotScrollOnRemount() async throws {
        let (root, manager, host, window) = try fixture()
        let policy = manager.experimentalPolicy
        let editor = manager.settingsEditor
        defer { window.close(); policy.onDisable = nil; try? FileManager.default.removeItem(at: root) }
        host.layoutSubtreeIfNeeded(); window.display()
        try await pause()
        let baseline = try XCTUnwrap(checkbox(host)).convert(.zero, to: host).y
        editor.pane = .sharing
        try await pause()
        policy.onDisable = { policy.shutdownStarted() }
        policy.setEnabled(false)
        try await pause()
        editor.pane = .general
        try await pause()
        policy.shutdownFinished(true)
        try await pause()
        XCTAssertEqual(editor.pane, .general)
        editor.pane = .advanced
        try await pause()
        let button = try XCTUnwrap(checkbox(host))
        XCTAssertFalse(window.firstResponder === button, "An abandoned request must not reclaim focus")
        XCTAssertEqual(button.convert(.zero, to: host).y, baseline, accuracy: 1,
                       "An abandoned request must not replay its scroll on remount")
    }

    @MainActor func testPanePickerRestoresFullWidthWhenSpaceReenablesSharing() async throws {
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            for delayed in [false, true] {
                let (root, manager, host, window) = try fixture()
                let policy = manager.experimentalPolicy
                let editor = manager.settingsEditor
                defer { window.close(); policy.onDisable = nil; try? FileManager.default.removeItem(at: root) }
                window.appearance = NSAppearance(named: appearance)
                host.layoutSubtreeIfNeeded(); window.display()
                try await pause()
                let original = try XCTUnwrap(panePicker(host))
                XCTAssertEqual(original.segmentCount, 3)
                let fullWidth = original.frame.width
                policy.onDisable = { policy.shutdownStarted(); if !delayed { policy.shutdownFinished(true) } }
                editor.pane = .sharing
                try await pause()
                policy.setEnabled(false)
                try await pause()
                if delayed { policy.shutdownFinished(true); try await pause() }
                XCTAssertEqual(editor.pane, .advanced)
                XCTAssertEqual(panePicker(host)?.segmentCount, 2)
                let toggle = try XCTUnwrap(checkbox(host))
                XCTAssertTrue(toggle.isEnabled)
                toggle.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                    modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                    characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49)))
                try await pause()
                XCTAssertTrue(policy.enabled)
                XCTAssertEqual(editor.pane, .advanced, "Re-enabling must not require switching panes")
                let restored = try XCTUnwrap(panePicker(host))
                XCTAssertEqual(restored.segmentCount, 3)
                XCTAssertEqual(restored.label(forSegment: restored.selectedSegment), "Advanced")
                XCTAssertEqual(restored.frame.width, fullWidth, accuracy: 1,
                               "The three-pane picker must immediately recover its full title width")
            }
        }
    }

    @MainActor func testOptInKeepsAdvancedPickerFocusInKeyWindow() async throws {
        let app = NSApplication.shared
        let (root, manager, host, window) = try fixture()
        let policy = manager.experimentalPolicy
        defer { window.close(); policy.onDisable = nil; try? FileManager.default.removeItem(at: root) }
        policy.onDisable = { policy.shutdownStarted(); policy.shutdownFinished(true) }
        policy.setEnabled(false)
        let previousPolicy = app.activationPolicy()
        defer { _ = app.setActivationPolicy(previousPolicy) }
        _ = app.setActivationPolicy(.regular)
        window.makeKeyAndOrderFront(nil); app.activate(ignoringOtherApps: true)
        for _ in 0..<20 {
            if app.isActive && window.isKeyWindow { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        try XCTSkipUnless(app.isActive && window.isKeyWindow, "Opt-in focus geometry requires an active key Settings window.")
        try await pause()
        for width in [460, 560] {
            window.setContentSize(NSSize(width: width, height: 700))
            try await pause()
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                window.appearance = NSAppearance(named: appearance)
                for iteration in 0..<3 {
                    let before = try XCTUnwrap(panePicker(host))
                    XCTAssertEqual(before.segmentCount, 2)
                    XCTAssertTrue(window.makeFirstResponder(before))
                    let twoPaneWidth = before.frame.width
                    let toggle = try XCTUnwrap(checkbox(host))
                    // Activate without transferring focus away from the reported focused-picker state.
                    toggle.performClick(nil)
                    try await pause()
                    let expanded = try XCTUnwrap(panePicker(host))
                    XCTAssertEqual(manager.settingsEditor.pane, .advanced)
                    XCTAssertEqual(expanded.label(forSegment: expanded.selectedSegment), "Advanced")
                    XCTAssertEqual(expanded.segmentCount, 3)
                    XCTAssertGreaterThan(expanded.frame.width, twoPaneWidth)
                    XCTAssertTrue(window.firstResponder === expanded, "Focus must follow Advanced into the new picker layout")
                    if let path = ProcessInfo.processInfo.environment["SWITCHBOARD_UI_SNAPSHOT_DIR"] {
                        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                        window.appearance?.performAsCurrentDrawingAppearance { host.cacheDisplay(in: host.bounds, to: bitmap) }
                        let directory = URL(fileURLWithPath: path)
                        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                        let name = "opt-in-focus-\(appearance == .aqua ? "light" : "dark")-\(iteration)-\(width).png"
                        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: directory.appendingPathComponent(name))
                    }
                    toggle.performClick(nil)
                    try await pause()
                    let collapsed = try XCTUnwrap(panePicker(host))
                    XCTAssertEqual(manager.settingsEditor.pane, .advanced)
                    XCTAssertEqual(collapsed.segmentCount, 2)
                    XCTAssertEqual(collapsed.frame.width, twoPaneWidth, accuracy: 1)
                    XCTAssertTrue(window.firstResponder === collapsed, "Opt-out must also refresh the focused native picker")
                }
            }
        }
    }

    @MainActor func testPaneChangesPreserveActualPickerCheckboxAndPortResponders() async throws {
        for width in [460, 560] {
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                let (root, manager, host, window) = try fixture()
                let policy = manager.experimentalPolicy
                defer { window.close(); policy.onDisable = nil; try? FileManager.default.removeItem(at: root) }
                policy.onDisable = { policy.shutdownStarted(); policy.shutdownFinished(true) }
                policy.setEnabled(false)
                window.setContentSize(NSSize(width: width, height: 700))
                window.appearance = NSAppearance(named: appearance)
                host.layoutSubtreeIfNeeded(); window.display()
                try await pause()
                for _ in 0..<3 {
                    XCTAssertTrue(window.makeFirstResponder(try XCTUnwrap(panePicker(host))))
                    let toggle = try XCTUnwrap(checkbox(host))
                    toggle.performClick(nil)
                    try await pause()
                    XCTAssertTrue(policy.enabled)
                    XCTAssertEqual(manager.settingsEditor.pane, .advanced)
                    XCTAssertTrue(window.firstResponder === panePicker(host), "Opt-in must retain actual picker focus")
                    XCTAssertTrue(window.makeFirstResponder(toggle))
                    toggle.performClick(nil)
                    try await pause()
                    XCTAssertTrue(window.firstResponder === toggle, "Opt-out must retain actual checkbox focus")
                    toggle.performClick(nil)
                    try await pause()
                    XCTAssertTrue(window.firstResponder === toggle, "Opt-in must not take focus from the checkbox")
                    toggle.performClick(nil)
                    try await pause()
                }
                manager.settingsEditor.portText = "80"
                XCTAssertFalse(manager.settingsEditor.save(using: manager))
                try await pause()
                func portField(_ view: NSView) -> NSTextField? {
                    if let field = view as? NSTextField, field.isEditable, field.stringValue == "80" { return field }
                    return view.subviews.lazy.compactMap { portField($0) }.first
                }
                let field = try XCTUnwrap(portField(host))
                XCTAssertTrue(window.makeFirstResponder(field))
                let responder = try XCTUnwrap(window.firstResponder as? NSTextView)
                try XCTUnwrap(checkbox(host)).performClick(nil)
                try await pause()
                XCTAssertTrue(window.firstResponder === responder, "Adding a pane must not take validation focus from Port")
            }
        }
    }

    @MainActor func testAdvancedOnlyToggleKeepsStripCentered() async throws {
        for width in [460, 560] {
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                let (root, manager, host, window) = try fixture()
                let policy = manager.experimentalPolicy
                defer { window.close(); policy.onDisable = nil; try? FileManager.default.removeItem(at: root) }
                policy.onDisable = { policy.shutdownStarted(); policy.shutdownFinished(true) }
                policy.setEnabled(false)
                window.setContentSize(NSSize(width: width, height: 700))
                window.appearance = NSAppearance(named: appearance)
                host.layoutSubtreeIfNeeded(); window.display()
                try await pause()
                XCTAssertTrue(window.makeFirstResponder(try XCTUnwrap(panePicker(host))))
                let toggle = try XCTUnwrap(checkbox(host))
                for _ in 0..<3 {
                    for enabled in [true, false] {
                        toggle.performClick(nil)
                        XCTAssertEqual(policy.enabled, enabled)
                        for delay in [35, 150] {
                            try await Task.sleep(for: .milliseconds(delay))
                            let picker = try XCTUnwrap(panePicker(host))
                            let bounds = picker.convert(picker.bounds, to: host)
                            XCTAssertEqual(bounds.midX, host.bounds.midX, accuracy: 1,
                                           "The strip must stay centered after \(enabled ? "opt-in" : "opt-out") on Advanced")
                            XCTAssertEqual(picker.segmentCount, enabled ? 3 : 2)
                            XCTAssertEqual(manager.settingsEditor.pane, .advanced)
                            XCTAssertTrue(window.firstResponder === picker)
                        }
                    }
                }
            }
        }
    }

    @MainActor private func pause() async throws { try await Task.sleep(for: .milliseconds(150)) }

    @MainActor private func checkbox(_ view: NSView) -> ExperimentalFeaturesToggle.Checkbox? {
        if let button = view as? ExperimentalFeaturesToggle.Checkbox { return button }
        return view.subviews.lazy.compactMap { self.checkbox($0) }.first
    }

    @MainActor private func panePicker(_ view: NSView) -> NSSegmentedControl? {
        if let control = view as? NSSegmentedControl, control.segmentCount > 0,
           control.label(forSegment: 0) == "General" { return control }
        return view.subviews.lazy.compactMap { self.panePicker($0) }.first
    }

    @MainActor private func fixture() throws -> (URL, Manager, NSHostingView<SettingsView>, NSWindow) {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var settings = Settings()
        settings.dataPath = root.appendingPathComponent("data").path
        settings.statePath = root.appendingPathComponent("state").path
        settings.startServer = false
        let file = root.appendingPathComponent("settings.json")
        try settings.save(file)
        let manager = Manager(settingsURL: file)
        manager.checkingReleases = true; manager.releaseLoader = { _ in [] }
        manager.settingsEditor.draft.dataPath = "/synthetic/data"
        manager.settingsEditor.draft.statePath = "/synthetic/state"
        manager.experimentalPolicy.setEnabled(true)
        manager.settingsEditor.pane = .advanced
        let host = NSHostingView(rootView: SettingsView(model: manager, appUpdater: AppUpdater(enabled: false)))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 700),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        return (root, manager, host, window)
    }
}
