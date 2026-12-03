import Foundation

@MainActor struct CloudflareProvider {
    struct Zone: Sendable {
        let account: String
        let id: String
        let domain: String
    }

    struct Reservation: Codable, Equatable, Sendable {
        let zone: String
        let account: String
        let tunnel: String
        let dnsRecord: String
        let origin: String
        let ingress: String

        var valid: Bool {
            guard CloudflareProvider.identifier(zone), CloudflareProvider.identifier(account),
                  UUID(uuidString: tunnel) != nil,
                  dnsRecord.isEmpty || CloudflareProvider.identifier(dnsRecord),
                  let url = URL(string: ingress), let port = url.port, (1...65535).contains(port),
                  ingress == "https://127.0.0.1:\(port)" else { return false }
            return (try? PublicSharingProof.origin(origin, mode: .stable)) != nil
        }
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

    var authorization: () throws -> Void = { try Task.checkCancellation() }
    func fenced(_ check: @escaping () throws -> Void) -> Self {
        var copy = self; copy.authorization = check; return copy
    }
    let token: String
    var fixtureTransport: (@Sendable (URLRequest) async throws -> (Data, URLResponse))? = nil

    nonisolated static func identifier(_ value: String) -> Bool {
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

    func reserve(_ provision: StableProvision, ca: URL) async throws -> (Reservation, String) {
        struct Tunnel: Decodable {
            let id: String
            let name: String
        }
        let origin = try PublicSharingProof.origin("https://" + provision.name + "." + provision.domain, mode: .stable)
        let tunnels = "accounts/\(provision.account)/cfd_tunnel"
        let results: [Tunnel] = try await request("GET", tunnels + "?name=\(provision.name)&is_deleted=false")
        let matches = results.filter { $0.name == provision.name }
        guard matches.count <= 1 else {
            throw ManagerError.invalid("Cloudflare returned multiple tunnels for the pending Custom Domain Link.")
        }
        let tunnel: Tunnel
        if let existing = matches.first {
            tunnel = existing
        } else {
            tunnel = try await request("POST", tunnels, [
                "name": provision.name, "config_src": "cloudflare"
            ])
        }
        guard tunnel.name == provision.name, UUID(uuidString: tunnel.id) != nil else {
            throw ManagerError.invalid("Cloudflare returned an invalid tunnel identifier.")
        }
        let route = Reservation(zone: provision.zone, account: provision.account, tunnel: tunnel.id,
                                dnsRecord: "", origin: origin.absoluteString, ingress: provision.ingress)
        try await setRoutes([route], ca: ca)
        let connector: String = try await request("GET", tunnels + "/" + tunnel.id + "/token")
        guard !connector.isEmpty, connector.utf8.count <= 2560,
              connector.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw ManagerError.invalid("Cloudflare did not return a usable connector token.")
        }
        return try await (addDNS(route), connector)
    }

    struct DNSRecord: Decodable {
        let id: String
        let name: String
        let content: String
        let type: String
    }

    func replacement(for old: Reservation, zone: Zone) throws -> Reservation {
        guard old.valid, old.zone == zone.id, old.account == zone.account else {
            throw ManagerError.invalid("Use the Cloudflare account and zone that own this Custom Domain Link.")
        }
        let label = "switchboard-" + UUID().uuidString.lowercased().prefix(12)
        let origin = try PublicSharingProof.origin("https://" + label + "." + zone.domain, mode: .stable)
        return Reservation(zone: old.zone, account: old.account, tunnel: old.tunnel,
                           dnsRecord: "", origin: origin.absoluteString, ingress: old.ingress)
    }

    func setRoutes(_ routes: [Reservation], ca: URL) async throws {
        struct Configuration: Decodable { let version: Int }
        guard let owner = routes.first,
              routes.allSatisfy({ $0.valid && $0.account == owner.account && $0.tunnel == owner.tunnel }) else {
            throw ManagerError.invalid("The Cloudflare tunnel reservation is invalid.")
        }
        var rules: [[String: Any]] = try routes.map { route in
            let url = try PublicSharingProof.origin(route.origin, mode: .stable)
            return ["hostname": url.host!, "service": route.ingress,
                    "originRequest": ["originServerName": SharingIdentity.serverName, "caPool": ca.path]]
        }
        rules.append(["service": "http_status:404"])
        let _: Configuration = try await request("PUT",
            "accounts/\(owner.account)/cfd_tunnel/\(owner.tunnel)/configurations",
            ["config": ["ingress": rules]])
    }

    func ownedDNS(_ route: Reservation) async throws -> DNSRecord? {
        guard route.valid else { throw ManagerError.invalid("The saved Cloudflare reservation is invalid.") }
        let host = try PublicSharingProof.origin(route.origin, mode: .stable).host!
        let records: [DNSRecord] = try await request("GET", "zones/\(route.zone)/dns_records?name=\(host)&type=CNAME")
        let sameHost = records.filter { $0.name == host }
        guard sameHost.count <= 1 else { throw ManagerError.invalid("The Custom Domain Link DNS record is ambiguous.") }
        guard let record = sameHost.first else { return nil }
        guard record.type == "CNAME", record.content == route.tunnel + ".cfargotunnel.com",
              Self.identifier(record.id), route.dnsRecord.isEmpty || route.dnsRecord == record.id else {
            throw ManagerError.invalid("The Custom Domain Link DNS record has changed. Check it in Cloudflare.")
        }
        return record
    }

    func addDNS(_ route: Reservation) async throws -> Reservation {
        let host = try PublicSharingProof.origin(route.origin, mode: .stable).host!
        let record: DNSRecord
        if let existing = try await ownedDNS(route) {
            record = existing
        } else {
            record = try await request("POST", "zones/\(route.zone)/dns_records", [
                "type": "CNAME", "name": host, "content": route.tunnel + ".cfargotunnel.com",
                "proxied": true, "ttl": 1
            ])
        }
        guard Self.identifier(record.id) else { throw ManagerError.invalid("Cloudflare returned an invalid DNS record identifier.") }
        return Reservation(zone: route.zone, account: route.account, tunnel: route.tunnel, dnsRecord: record.id,
                           origin: route.origin, ingress: route.ingress)
    }

    func retireDNS(_ route: Reservation) async throws {
        struct Deleted: Decodable { let id: String }
        if let owned = try await ownedDNS(route) {
            let _: Deleted = try await request("DELETE", "zones/\(route.zone)/dns_records/\(owned.id)")
        }
    }

    private func request<Result: Decodable>(_ method: String, _ path: String, _ body: [String: Any]? = nil) async throws -> Result {
        try authorization()
        guard let url = URL(string: "https://api.cloudflare.com/client/v4/" + path),
              url.scheme == "https", url.host == "api.cloudflare.com", url.fragment == nil else {
            throw ManagerError.invalid("The Cloudflare resource path is invalid.")
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = method
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (bytes, response): (Data, URLResponse)
        if let fixtureTransport {
            (bytes, response) = try await fixtureTransport(request)
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.httpShouldSetCookies = false
            configuration.timeoutIntervalForResource = 20
            let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            (bytes, response) = try await session.data(for: request)
        }
        try authorization()
        guard let status = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status),
              let reply = try? JSONDecoder().decode(Reply<Result>.self, from: bytes),
              reply.success, let result = reply.result else {
            throw ManagerError.invalid("Cloudflare could not complete the request. Check the account, zone and token permissions.")
        }
        return result
    }
}
