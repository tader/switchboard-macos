import AppKit
import Darwin

/// Filesystem operations are separate from the launch UI so failure and race paths can be tested.
struct ApplicationInstallation: Sendable {
    let source: URL
    let applications: URL
    var destination: URL { applications.appendingPathComponent("Switchboard.app") }

    static func needsPrompt(bundleURL: URL, identifier: String?, applications: URL = URL(fileURLWithPath: "/Applications")) -> Bool {
        guard bundleURL.pathExtension == "app", identifier == "nl.tader.Switchboard" else { return false }
        let path = bundleURL.resolvingSymlinksInPath().standardizedFileURL.path
        return !path.hasPrefix(applications.resolvingSymlinksInPath().standardizedFileURL.path + "/")
    }

    var destinationExists: Bool {
        // Unlike fileExists, lstat also detects a dangling symbolic link.
        var info = stat()
        return destination.path.withCString { lstat($0, &info) } == 0
    }

    var canInstall: Bool {
        FileManager.default.isWritableFile(atPath: applications.path)
    }

    func install(beforePublish: @Sendable () throws -> Void = {}) throws {
        let fm = FileManager.default
        let staging = applications.appendingPathComponent(".Switchboard-install-\(UUID().uuidString)")
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: staging) }
        let copy = staging.appendingPathComponent("Switchboard.app")
        // Copy before publishing: cross-volume and read-only sources remain usable on failure.
        try fm.copyItem(at: source, to: copy)
        try beforePublish()
        let result = copy.path.withCString { from in
            destination.path.withCString { to in renamex_np(from, to, UInt32(RENAME_EXCL)) }
        }
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}

@MainActor public enum ApplicationInstallPrompt {
    /// False means the launch ended before any manager, updater or service was initialized.
    public static func continueLaunch(bundle: Bundle = .main, applications: URL = URL(fileURLWithPath: "/Applications")) async -> Bool {
        guard ApplicationInstallation.needsPrompt(bundleURL: bundle.bundleURL, identifier: bundle.bundleIdentifier, applications: applications) else { return true }
        let installation = ApplicationInstallation(source: bundle.bundleURL, applications: applications)
        if installation.destinationExists { return conflict(installation) }
        guard installation.canInstall else { return manual(source: installation.source, failed: false) }
        guard alert("Move Switchboard to Applications?", "Switchboard should run from the Applications folder. Move it there, then open the installed copy.", primary: "Move to Applications", cancel: "Cancel", explicitAction: true) else { return true }

        let progress = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 110), styleMask: [.titled], backing: .buffered, defer: false)
        progress.isReleasedWhenClosed = false
        progress.title = "Switchboard"
        let label = NSTextField(labelWithString: "Moving Switchboard to Applications…")
        label.frame = NSRect(x: 24, y: 65, width: 340, height: 20)
        let spinner = NSProgressIndicator(frame: NSRect(x: 24, y: 28, width: 332, height: 16))
        spinner.isIndeterminate = true; spinner.style = .bar; spinner.startAnimation(nil)
        progress.contentView?.addSubview(label); progress.contentView?.addSubview(spinner)
        progress.center(); progress.makeKeyAndOrderFront(nil)
        do {
            try await Task.detached { try installation.install() }.value
        } catch {
            progress.close()
            if installation.destinationExists { return conflict(installation) }
            return manual(source: installation.source, failed: true)
        }
        progress.close()
        // Only discard the source after the complete installed copy has been published.
        // Read-only volumes and translocated downloads may leave a source behind.
        try? FileManager.default.trashItem(at: installation.source, resultingItemURL: nil)
        if alert("Switchboard Is in Applications", "You can also open Switchboard from Applications in Finder.", primary: "Open Switchboard", cancel: "Done") {
            do {
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.createsNewApplicationInstance = true
                _ = try await NSWorkspace.shared.openApplication(at: installation.destination, configuration: configuration)
            } catch {
                if alert("Open Switchboard from Applications", "In Finder, open Switchboard from the Applications folder.", primary: "Show in Finder", cancel: "Done") {
                    NSWorkspace.shared.activateFileViewerSelecting([installation.destination])
                }
            }
        }
        return false
    }

    private static func conflict(_ installation: ApplicationInstallation) -> Bool {
        let isSwitchboard = Bundle(url: installation.destination)?.bundleIdentifier == "nl.tader.Switchboard"
        let title = isSwitchboard ? "Switchboard Is Already in Applications" : "The Switchboard Location Is Taken"
        let message = isSwitchboard ? "Use the existing copy in Applications." : "An item named Switchboard.app is already in Applications. Review it in Finder before installing Switchboard."
        if alert(title, message, primary: "Show in Finder", cancel: "Cancel") {
            NSWorkspace.shared.activateFileViewerSelecting([installation.destination]); return false
        }
        return true
    }

    private static func manual(source: URL, failed: Bool) -> Bool {
        if alert(failed ? "Switchboard Couldn’t Be Moved" : "Install Switchboard in Applications", "In Finder, drag Switchboard to Applications, then open it from there.", primary: "Show in Finder", cancel: "Cancel") {
            NSWorkspace.shared.activateFileViewerSelecting([source]); return false
        }
        return true
    }

    private static func alert(_ title: String, _ message: String, primary: String, cancel: String, explicitAction: Bool = false) -> Bool {
        let alert = NSAlert()
        alert.icon = NSImage(named: NSImage.applicationIconName)
        alert.messageText = title; alert.informativeText = message
        alert.addButton(withTitle: primary); alert.addButton(withTitle: cancel)
        // AppKit assigns default shortcuts during layout; override them afterwards.
        alert.layout()
        alert.buttons[1].keyEquivalent = "\u{1b}"
        if explicitAction {
            alert.buttons[0].keyEquivalent = ""
            alert.window.defaultButtonCell = nil
        }
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }
}
