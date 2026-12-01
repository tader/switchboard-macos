import Foundation
import XCTest
@testable import ManagerKit

final class CloudflaredInstallerTests: XCTestCase {
    @MainActor func testInvalidDownloadLeavesVerifiedHelperInPlace() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let storage = root.appendingPathComponent("helper")
        let invalid = root.appendingPathComponent("invalid.tgz")
        try Data("invalid archive".utf8).write(to: invalid)

        let fixture = ProcessInfo.processInfo.environment["SWITCHBOARD_TEST_CLOUDFLARED_ARCHIVE"]
        let installed: URL?
        if let fixture {
            let helper = try await CloudflaredInstaller.install(in: storage, fixtureArchive: URL(fileURLWithPath: fixture))
            installed = helper
            let cached = try await CloudflaredInstaller.install(in: storage, fixtureArchive: invalid)
            XCTAssertEqual(cached, helper)
            let permissions = try files.attributesOfItem(atPath: helper.path)[.posixPermissions] as? NSNumber
            XCTAssertEqual(permissions?.intValue, 0o700)
        } else {
            installed = nil
        }

        let fresh = root.appendingPathComponent("fresh")
        do {
            _ = try await CloudflaredInstaller.install(in: fresh, fixtureArchive: invalid)
            XCTFail("An invalid helper archive was installed")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("integrity verification"))
        }
        XCTAssertEqual(try files.contentsOfDirectory(atPath: fresh.path), [])
        if let installed {
            XCTAssertEqual(try files.contentsOfDirectory(atPath: storage.path), [installed.lastPathComponent])
        }
    }
}
