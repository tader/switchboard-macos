import Darwin
import Foundation
import XCTest
@testable import ManagerKit

final class ExperimentalLocalContinuityTests: XCTestCase {
    @MainActor func testAuthenticatedLocalAccessSurvivesDisableAndFailedStopRetry() async throws {
        guard let assets = ProcessInfo.processInfo.environment["SWITCHBOARD_TEST_RUNTIME_ASSETS"] else {
            throw XCTSkip("Set SWITCHBOARD_TEST_RUNTIME_ASSETS to exercise authenticated released-core continuity")
        }
        let runtime = URL(fileURLWithPath: assets).appendingPathComponent("runtime")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let data = root.appendingPathComponent("data")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: assets).appendingPathComponent("seed"), to: data)
        let tokenFile = root.appendingPathComponent("fixture-token.json")
        let seed = Process()
        seed.executableURL = runtime.appendingPathComponent("bin/node")
        seed.currentDirectoryURL = runtime
        seed.environment = ["PATH": "/usr/bin:/bin", "SWITCHBOARD_DATA_DIR": data.path, "FIXTURE_TOKEN_FILE": tokenFile.path]
        seed.arguments = ["--input-type=module", "-e", "import fs from 'node:fs';import{initDb,db,one}from'./server/db.ts';import{initKey}from'./server/crypto.ts';import{createToken}from'./server/users.ts';initKey();initDb();const user=one('SELECT id FROM users WHERE username=?','admin');fs.writeFileSync(process.env.FIXTURE_TOKEN_FILE,JSON.stringify(createToken(user.id,'local fixture',['fixture-only'])));db.close()"]
        seed.standardOutput = FileHandle.nullDevice; seed.standardError = FileHandle.nullDevice
        try seed.run(); seed.waitUntilExit()
        XCTAssertEqual(seed.terminationStatus, 0)
        let token = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: tokenFile)) as? [String: Any])
        let secret = try XCTUnwrap(token["secret"] as? String)
        var settings = Settings()
        settings.dataPath = data.path; settings.statePath = root.appendingPathComponent("state").path
        settings.runtimePath = runtime.path; settings.configured = true; settings.port = try availablePort()
        settings.browserURL = settings.appURL
        let file = root.appendingPathComponent("settings.json")
        try settings.save(file)
        let manager = Manager(settingsURL: file)
        manager.browserOpener = { _ in }; manager.runtimeTokenReader = { nil }
        manager.start()
        for _ in 0..<1000 {
            if manager.publicSharingIPC.capability != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard let capability = manager.publicSharingIPC.capability else {
            manager.stop()
            return XCTFail("Released runtime did not expose the v2 sharing bridge")
        }
        let http = URLSession(configuration: .ephemeral)
        defer { http.invalidateAndCancel() }
        let base = settings.appURL
        var login = URLRequest(url: URL(string: base + "/api/auth/login")!)
        login.httpMethod = "POST"; login.setValue(base, forHTTPHeaderField: "Origin")
        login.setValue("application/json", forHTTPHeaderField: "Content-Type")
        login.httpBody = Data("{\"username\":\"admin\",\"password\":\"synthetic-test-password\"}".utf8)
        let (_, loginResponse) = try await http.data(for: login)
        XCTAssertEqual((loginResponse as? HTTPURLResponse)?.statusCode, 200)
        let cookie = try XCTUnwrap((loginResponse as? HTTPURLResponse)?.value(forHTTPHeaderField: "Set-Cookie"))
            .components(separatedBy: ";").first!
        func continuity() async throws {
            for path in ["/", "/api/me"] {
                var request = URLRequest(url: URL(string: base + path)!)
                request.setValue(cookie, forHTTPHeaderField: "Cookie")
                let (_, response) = try await http.data(for: request)
                XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            }
            var api = URLRequest(url: URL(string: base + "/api/me")!)
            api.setValue("Bearer " + secret, forHTTPHeaderField: "Authorization")
            let (bytes, response) = try await http.data(for: api)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            let user = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            let scope = try XCTUnwrap(user["token"] as? [String: Any])
            XCTAssertEqual(scope["connectionIds"] as? [String], ["fixture-only"])
            var mcp = URLRequest(url: URL(string: base + "/mcp")!)
            mcp.httpMethod = "POST"; mcp.setValue("Bearer " + secret, forHTTPHeaderField: "Authorization")
            mcp.setValue("application/json", forHTTPHeaderField: "Content-Type")
            mcp.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            mcp.httpBody = Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{},\"clientInfo\":{\"name\":\"local-fixture\",\"version\":\"1\"}}}".utf8)
            let (result, mcpResponse) = try await http.data(for: mcp)
            XCTAssertEqual((mcpResponse as? HTTPURLResponse)?.statusCode, 200)
            XCTAssertTrue(String(decoding: result, as: UTF8.self).contains("serverInfo"))
            XCTAssertTrue(manager.isRunning)
            XCTAssertNotNil(manager.publicSharingIPC.capability)
        }
        do {
            try await continuity()
            manager.experimentalPolicy.setEnabled(true)
            try manager.experimentalPolicy.protectIngress(instance: capability.instance, owner: manager.sharingCoreIdentity)
            manager.accountCommandWriter = { _ in false }
            manager.experimentalPolicy.setEnabled(false)
            for _ in 0..<100 {
                if !manager.experimentalPolicy.stopping { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(manager.experimentalPolicy.shutdownPending)
            try await continuity()
            manager.accountCommandWriter = nil
            let stopped = await manager.sharingSession.stop()
            XCTAssertTrue(stopped)
            try await continuity()
            XCTAssertTrue(manager.experimentalPolicy.stopped)
        } catch {
            manager.accountCommandWriter = nil; manager.stop()
            for _ in 0..<500 { if !manager.isRunning { break }; try? await Task.sleep(for: .milliseconds(20)) }
            throw error
        }
        manager.stop()
        for _ in 0..<500 { if !manager.isRunning { break }; try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(manager.isRunning)
    }

    private func availablePort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET); address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0 else { throw POSIXError(.EIO) }
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) } }
        return Int(UInt16(bigEndian: address.sin_port))
    }
}
