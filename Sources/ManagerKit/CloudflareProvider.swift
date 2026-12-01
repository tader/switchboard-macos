import Foundation

struct CloudflareProvider {
    struct Zone: Sendable {
        let account: String
        let id: String
        let domain: String
    }

    struct Reservation: Codable, Sendable {
        let zone: String
        let account: String
        let tunnel: String
        let dnsRecord: String
        let origin: String
        let ingress: String
    }

    private struct Reply<Result: Decodable>: Decodable {
        let success: Bool
        let result: Result?
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }

    let token: String

    static func identifier(_ value: String) -> Bool {
        value.utf8.count == 32 && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }

    func verify(account: String, zone: String) async throws -> Zone {
        struct ZoneRecord: Decodable {
            struct Account: Decodable { let id: String }
            let id: String
            let name: String
            let status: String
            let account: Account
        }
        guard Self.identifier(account), Self.identifier(zone),
              !token.isEmpty, token.utf8.count <= 256, token.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw ManagerError.invalid("Enter a Cloudflare Account ID, Zone ID and API token.")
        }
        let record: ZoneRecord = try await request("GET", "zones/\(zone)")
        guard record.id == zone, record.account.id == account, record.status == "active",
              (try? PublicSharingProof.origin("https://" + record.name, mode: .stable)) != nil else {
            throw ManagerError.invalid("Cloudflare did not return an active domain for the supplied account and zone.")
        }
        return Zone(account: account, id: zone, domain: record.name)
    }

    func reserve(zone: Zone, ingress: URL, ca: URL) async throws -> (Reservation, String) {
        struct Resource: Decodable { let id: String }
        struct Configuration: Decodable { let version: Int }
        let name = "switchboard-" + UUID().uuidString.lowercased().prefix(12)
        let host = name + "." + zone.domain
        let origin = try PublicSharingProof.origin("https://" + host, mode: .stable)
        let tunnels = "accounts/\(zone.account)/cfd_tunnel"
        let tunnel: Resource = try await request("POST", tunnels, [
            "name": name, "config_src": "cloudflare"
        ])
        guard UUID(uuidString: tunnel.id) != nil else {
            throw ManagerError.invalid("Cloudflare returned an invalid tunnel identifier.")
        }
        let tunnelPath = tunnels + "/" + tunnel.id
        do {
            let _: Configuration = try await request("PUT", tunnelPath + "/configurations", [
                "config": ["ingress": [
                    ["hostname": host, "service": ingress.absoluteString,
                     "originRequest": ["originServerName": SharingIdentity.serverName, "caPool": ca.path]],
                    ["service": "http_status:404"]
                ]]
            ])
            let connector: String = try await request("GET", tunnelPath + "/token")
            guard !connector.isEmpty, connector.utf8.count <= 2560,
                  connector.utf8.allSatisfy({ (33...126).contains($0) }) else {
                throw ManagerError.invalid("Cloudflare did not return a usable connector token.")
            }
            let dns: Resource = try await request("POST", "zones/\(zone.id)/dns_records", [
                "type": "CNAME", "name": host, "content": tunnel.id + ".cfargotunnel.com",
                "proxied": true, "ttl": 1
            ])
            return (Reservation(zone: zone.id, account: zone.account, tunnel: tunnel.id,
                                dnsRecord: dns.id, origin: origin.absoluteString, ingress: ingress.absoluteString), connector)
        } catch {
            let cleanup = Task { let _: Resource = try await request("DELETE", tunnelPath) }
            _ = await cleanup.result
            throw error
        }
    }

    private func request<Result: Decodable>(_ method: String, _ path: String, _ body: [String: Any]? = nil) async throws -> Result {
        let url = URL(string: "https://api.cloudflare.com/client/v4/" + path)!
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = method
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForResource = 20
        let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.data(for: request)
        guard let status = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status),
              let reply = try? JSONDecoder().decode(Reply<Result>.self, from: bytes),
              reply.success, let result = reply.result else {
            throw ManagerError.invalid("Cloudflare could not complete the request. Check the account, zone and token permissions.")
        }
        return result
    }
}
