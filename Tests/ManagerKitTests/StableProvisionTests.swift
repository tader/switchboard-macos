import Foundation
import XCTest
@testable import ManagerKit

final class StableProvisionTests: XCTestCase {
    @MainActor func testResumeAfterLostCreateResponseReusesTunnelAndDNS() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let zone = CloudflareProvider.Zone(account: String(repeating: "a", count: 32),
            id: String(repeating: "b", count: 32), domain: "example.com")
        let ingress = try XCTUnwrap(URL(string: "https://127.0.0.1:1234"))
        let provision = StableProvision(zone: zone, ingress: ingress)
        try provision.save(in: directory)
        let fixture = ProvisionFixture(name: provision.name)
        let provider = CloudflareProvider(token: "fixture") { try await fixture.call($0) }
        let ca = directory.appendingPathComponent("origin-ca.pem")

        do {
            _ = try await provider.reserve(provision, ca: ca)
            XCTFail("Expected the first tunnel response to be lost")
        } catch {
            XCTAssertEqual(error as? URLError, URLError(.networkConnectionLost))
        }

        let resumed = try XCTUnwrap(StableProvision.load(from: directory))
        XCTAssertTrue(resumed.matches(zone: zone, ingress: ingress))
        XCTAssertFalse(resumed.matches(zone: zone, ingress: try XCTUnwrap(URL(string: "https://127.0.0.1:4321"))))
        let (first, credential) = try await provider.reserve(resumed, ca: ca)
        let (second, _) = try await provider.reserve(resumed, ca: ca)
        XCTAssertEqual(first, second)
        XCTAssertEqual(first.origin, "https://" + provision.name + ".example.com")
        XCTAssertEqual(credential, "fixture-connector")
        let counts = await fixture.creates
        XCTAssertEqual(counts, [1, 1])
        try StableProvision.finish(in: directory)
        XCTAssertNil(try StableProvision.load(from: directory))
    }
}

private actor ProvisionFixture {
    let name: String
    let tunnelID = "2779999d-22fd-4810-812c-2e0195528095"
    let recordID = String(repeating: "c", count: 32)
    private(set) var creates = [0, 0]

    init(name: String) { self.name = name }

    func call(_ request: URLRequest) throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(request.url)
        let method = try XCTUnwrap(request.httpMethod)
        let tunnel = ["id": tunnelID, "name": name]
        let record = ["id": recordID, "name": name + ".example.com",
                      "content": tunnelID + ".cfargotunnel.com", "type": "CNAME"]
        let result: Any
        switch (method, url.lastPathComponent) {
        case ("GET", "cfd_tunnel"):
            XCTAssertTrue(url.absoluteString.contains("name=" + name))
            result = creates[0] == 0 ? [] : [tunnel]
        case ("POST", "cfd_tunnel"):
            creates[0] += 1
            throw URLError(.networkConnectionLost)
        case ("PUT", "configurations"): result = ["version": 1]
        case ("GET", "token"): result = "fixture-connector"
        case ("GET", "dns_records"): result = creates[1] == 0 ? [] : [record]
        case ("POST", "dns_records"):
            creates[1] += 1
            result = record
        default: throw URLError(.badURL)
        }
        let body = try JSONSerialization.data(withJSONObject: ["success": true, "result": result])
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        return (body, response)
    }
}
