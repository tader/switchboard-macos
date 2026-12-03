import Foundation
import XCTest
@testable import ManagerKit

final class SharingIdentityTests: XCTestCase {
    func testGeneratedIdentityUsesNamedCurveForCloudflared() throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        XCTAssertTrue(try SharingIdentity.generate(in: scratch).usesNamedCurve)

        // LibreSSL's default explicit-parameter encoding is what earlier versions stored.
        let explicit = scratch.appendingPathComponent("explicit.pem")
        try RuntimeInstaller.runTool("/usr/bin/openssl", [
            "req", "-new", "-x509", "-nodes", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1",
            "-days", "1", "-subj", "/CN=\(SharingIdentity.serverName)",
            "-out", explicit.path, "-keyout", scratch.appendingPathComponent("explicit.key").path
        ])
        let legacy = SharingIdentity(certificate: try String(contentsOf: explicit, encoding: .utf8), privateKey: "")
        XCTAssertFalse(legacy.usesNamedCurve)
    }
}

final class SharingIdentityRepinTests: XCTestCase {
    func testRepinKeepsStablePortAndMovesFingerprint() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let old = try SharingIdentity.generate(in: root), new = try SharingIdentity.generate(in: root)
        let file = root.appendingPathComponent("public-ingress.json")
        let original = try JSONSerialization.data(withJSONObject: ["version": 1, "port": 51234,
                                                                   "fingerprint256": XCTUnwrap(old.fingerprint256)])
        try original.write(to: file)
        try SharingIdentity.repinStableEndpoint(dataPath: root.path, from: old, to: new)
        let value = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        XCTAssertEqual(value.count, 3)
        XCTAssertEqual(value["version"] as? Int, 1)
        XCTAssertEqual(value["port"] as? Int, 51234)
        XCTAssertEqual(value["fingerprint256"] as? String, new.fingerprint256)

        // A pin for some other certificate is left for explicit recovery.
        try original.write(to: file)
        try SharingIdentity.repinStableEndpoint(dataPath: root.path, from: new, to: old)
        XCTAssertEqual(try Data(contentsOf: file), original)
    }
}
