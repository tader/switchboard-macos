import Foundation
import XCTest
@testable import ManagerKit

@MainActor final class StableRotationTests: XCTestCase {
    func testJournalSelectsTheCorrectRouteBeforeAndAfterCommit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let zone = String(repeating: "a", count: 32)
        let account = String(repeating: "b", count: 32)
        let tunnel = "2779999D-22FD-4810-812C-2E0195528095"
        let oldDNS = String(repeating: "c", count: 32)
        let newDNS = String(repeating: "d", count: 32)
        let old = CloudflareProvider.Reservation(zone: zone, account: account, tunnel: tunnel,
            dnsRecord: oldDNS, origin: "https://old.example.com", ingress: "https://127.0.0.1:1234")
        let replacement = CloudflareProvider.Reservation(zone: zone, account: account, tunnel: tunnel,
            dnsRecord: newDNS, origin: "https://new.example.com", ingress: old.ingress)

        for committed in [false, true] {
            let retained = committed ? replacement : old
            let retired = committed ? old : replacement
            let ledger = Ledger(failFirstDelete: committed)
            let provider = CloudflareProvider(token: "fixture-token") { request in
                let url = try XCTUnwrap(request.url)
                let method = try XCTUnwrap(request.httpMethod)
                let retiredHost = try XCTUnwrap(URL(string: retired.origin)?.host)
                await ledger.append(method)
                XCTAssertEqual(url.host, "api.cloudflare.com")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-token")
                let result: Any
                switch method {
                case "PUT":
                    let bytes = try XCTUnwrap(request.httpBody)
                    let json = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
                    let config = try XCTUnwrap(json["config"] as? [String: Any])
                    let rules = try XCTUnwrap(config["ingress"] as? [[String: Any]])
                    XCTAssertEqual(rules.compactMap { $0["hostname"] as? String }, [URL(string: retained.origin)?.host].compactMap { $0 })
                    result = ["version": 1]
                case "GET" where url.lastPathComponent == "configurations":
                    let ca = root.appendingPathComponent("origin-ca.pem")
                    let rules: [[String: Any]] = try [old, replacement].map { route in
                        ["hostname": try XCTUnwrap(URL(string: route.origin)?.host), "service": route.ingress,
                         "originRequest": ["originServerName": SharingIdentity.serverName, "caPool": ca.path]]
                    }
                    result = ["config": ["ingress": rules + [["service": "http_status:404"]]]]
                case "GET":
                    XCTAssertTrue(url.absoluteString.contains("name=" + retiredHost))
                    result = [["name": retiredHost, "id": retired.dnsRecord,
                               "content": tunnel + ".cfargotunnel.com", "type": "CNAME"]]
                case "DELETE":
                    XCTAssertTrue(url.path.hasSuffix(retired.dnsRecord))
                    if await ledger.shouldFailDelete() { throw PublicSharingIPCError.rejected }
                    result = ["id": retired.dnsRecord]
                default:
                    throw PublicSharingIPCError.rejected
                }
                let data = try JSONSerialization.data(withJSONObject: ["success": true, "result": result])
                return (data, try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
            }
            try StableRotation(old: old, replacement: replacement, committed: committed).save(in: root)
            if committed {
                do {
                    try await StableRotation.load(from: root)?.finish(in: root, provider: provider)
                    XCTFail("The injected DNS failure did not interrupt cleanup")
                } catch {
                    XCTAssertEqual(error as? PublicSharingIPCError, .rejected)
                }
                XCTAssertEqual(try StableRotation.load(from: root)?.retained, replacement)
            }
            let recovered = try XCTUnwrap(StableRotation.load(from: root))
            try await recovered.finish(in: root, provider: provider)
            XCTAssertNil(try StableRotation.load(from: root))
            let saved = try JSONDecoder().decode(CloudflareProvider.Reservation.self,
                from: Data(contentsOf: root.appendingPathComponent("stable.json")))
            XCTAssertEqual(saved, retained)
            let calls = await ledger.calls
            let pass = ["GET", "PUT", "GET", "DELETE"]
            XCTAssertEqual(calls, committed ? pass + pass : pass)
        }
    }
}

private actor Ledger {
    private(set) var calls: [String] = []
    private var failFirstDelete: Bool

    init(failFirstDelete: Bool) { self.failFirstDelete = failFirstDelete }

    func shouldFailDelete() -> Bool {
        defer { failFirstDelete = false }
        return failFirstDelete
    }

    func append(_ method: String) { calls.append(method) }
}
