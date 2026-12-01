import XCTest
@testable import ManagerKit

final class ApplicationInstallationTests: XCTestCase {
    func testPromptOnlyForPackagedCopiesOutsideResolvedApplications() {
        XCTAssertFalse(ApplicationInstallation.needsPrompt(bundleURL: URL(fileURLWithPath: "/Applications/Switchboard.app"), identifier: "nl.tader.Switchboard"))
        XCTAssertFalse(ApplicationInstallation.needsPrompt(bundleURL: URL(fileURLWithPath: "/Applications/Tools/Switchboard.app"), identifier: "nl.tader.Switchboard"))
        XCTAssertFalse(ApplicationInstallation.needsPrompt(bundleURL: URL(fileURLWithPath: "/tmp/SwitchboardMenu"), identifier: "nl.tader.Switchboard"))
        XCTAssertTrue(ApplicationInstallation.needsPrompt(bundleURL: URL(fileURLWithPath: "/Applications-old/Switchboard.app"), identifier: "nl.tader.Switchboard"))
        XCTAssertTrue(ApplicationInstallation.needsPrompt(bundleURL: URL(fileURLWithPath: "/Downloads/Switchboard.app"), identifier: "nl.tader.Switchboard"))
    }

    func testResolvedParentSymlinkUsesApplicationsLocation() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let applications = root.appendingPathComponent("Applications")
        let bundle = applications.appendingPathComponent("Switchboard.app")
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let link = root.appendingPathComponent("Linked Applications")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: applications.path)
        XCTAssertFalse(ApplicationInstallation.needsPrompt(bundleURL: link.appendingPathComponent("Switchboard.app"), identifier: "nl.tader.Switchboard", applications: applications))
    }

    func testInstallAndConflictingDestinationPreserveSourceAndInstalledContents() throws {
        try withInstallation { installation in
            try installation.install()
            XCTAssertEqual(try contents(installation.destination), "source")
            XCTAssertEqual(try contents(installation.source), "source")
            XCTAssertThrowsError(try installation.install())
            XCTAssertEqual(try contents(installation.destination), "source")
            XCTAssertEqual(try contents(installation.source), "source")
        }
    }

    func testDestinationAppearingDuringCopyIsNeverReplaced() throws {
        try withInstallation { installation in
            XCTAssertThrowsError(try installation.install {
                try FileManager.default.createDirectory(at: installation.destination, withIntermediateDirectories: false)
                try Data("existing".utf8).write(to: installation.destination.appendingPathComponent("payload"))
            })
            XCTAssertEqual(try contents(installation.destination), "existing")
            XCTAssertEqual(try contents(installation.source), "source")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: installation.applications.path), ["Switchboard.app"])
        }
    }

    func testDanglingDestinationSymlinkIsConflict() throws {
        try withInstallation { installation in
            try FileManager.default.createSymbolicLink(atPath: installation.destination.path, withDestinationPath: "/nonexistent-switchboard-target")
            XCTAssertTrue(installation.destinationExists)
            XCTAssertThrowsError(try installation.install())
            XCTAssertEqual(try contents(installation.source), "source")
        }
    }

    func testCopyFailureLeavesSourceAndNoPartialDestination() throws {
        try withInstallation { installation in
            try FileManager.default.createSymbolicLink(atPath: installation.source.appendingPathComponent("link").path, withDestinationPath: "/missing")
            XCTAssertThrowsError(try installation.install { throw POSIXError(.EACCES) })
            XCTAssertEqual(try contents(installation.source), "source")
            XCTAssertFalse(installation.destinationExists)
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: installation.applications.path).isEmpty)
        }
    }

    private func contents(_ url: URL) throws -> String {
        try String(contentsOf: url.appendingPathComponent("payload"), encoding: .utf8)
    }

    private func withInstallation(_ body: (ApplicationInstallation) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Downloads/Switchboard.app")
        let applications = root.appendingPathComponent("Applications")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: applications, withIntermediateDirectories: false)
        try Data("source".utf8).write(to: source.appendingPathComponent("payload"))
        try body(ApplicationInstallation(source: source, applications: applications))
    }
}
