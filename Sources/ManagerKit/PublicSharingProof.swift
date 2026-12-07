import Foundation

enum PublicSharingProofError: Error {
    case invalidOrigin, invalidChallenge, unexpectedResponse, discoveryMismatch
    case httpStatus(Int), invalidResponse, responseTooLarge
}

struct PublicSharingProof {
    static func failureMessage(for error: Error) -> String? {
        if let network = error as? URLError {
            switch network.code {
            case .cannotFindHost, .dnsLookupFailed:
                return "The public hostname could not be found (DNS). Try Start again. If it persists, check your network’s DNS settings."
            case .timedOut:
                return "The public access check timed out. Check your connection and try Start again."
            case .notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost:
                return "The public link could not be reached. Check your connection and try Start again."
            case .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted,
                 .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid:
                return "A secure connection to the public link could not be verified. Check your network and try Start again."
            default: break
            }
        }
        guard let proof = error as? PublicSharingProofError else { return nil }
        switch proof {
        case .invalidOrigin, .invalidChallenge:
            return "The public link’s verification details are invalid or expired. Try Start again."
        case .unexpectedResponse, .httpStatus, .invalidResponse, .responseTooLarge:
            return "The public link did not return Switchboard’s verification response. Try Start again."
        case .discoveryMismatch:
            return "The public link’s API settings could not be verified. Try Start again."
        }
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }

    static func origin(_ value: String, mode: PublicSharingMode) throws -> URL {
        guard let url = URL(string: value), let host = url.host, host.utf8.count <= 253,
              value == "https://" + host,
              host.range(of: #"^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+$"#,
                         options: .regularExpression) == host.startIndex..<host.endIndex else {
            throw PublicSharingProofError.invalidOrigin
        }
        if mode == .instant {
            let labels = host.split(separator: ".")
            guard labels.count == 3, labels.suffix(2).joined(separator: ".") == "trycloudflare.com" else {
                throw PublicSharingProofError.invalidOrigin
            }
        }
        return url
    }

    static func verify(origin: URL, probe: String, expected: String, expiresAt: Date,
                       configuration: URLSessionConfiguration = .ephemeral) async throws {
        guard let url = URL(string: probe), let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == "https", components.host == origin.host,
              components.port == nil, components.user == nil, components.password == nil, components.fragment == nil,
              components.percentEncodedPath == "/.well-known/switchboard-ingress-proof",
              let query = components.queryItems, query.count == 1, query[0].name == "challenge",
              let challenge = query[0].value, !challenge.isEmpty,
              !expected.isEmpty, expected.utf8.count <= 1024, expiresAt.timeIntervalSinceNow > 1 else {
            throw PublicSharingProofError.invalidChallenge
        }
        let bytes = try await get(url, timeout: min(8, expiresAt.timeIntervalSinceNow - 1), limit: 1024,
                                  configuration: configuration)
        guard Date() < expiresAt, bytes == Data(expected.utf8) else {
            throw PublicSharingProofError.unexpectedResponse
        }
    }

    static func verifyDiscovery(origin: URL, configuration: URLSessionConfiguration = .ephemeral) async throws {
        struct AuthorizationServer: Decodable { let issuer: String }
        struct ProtectedResource: Decodable { let resource: String; let authorization_servers: [String] }

        let issuer = origin.absoluteString
        let authorizationURL = origin.appending(path: ".well-known/oauth-authorization-server")
        let resourceURL = origin.appending(path: ".well-known/oauth-protected-resource/mcp")
        async let authorization = get(authorizationURL, timeout: 8, limit: 32_768, configuration: configuration)
        async let resource = get(resourceURL, timeout: 8, limit: 32_768, configuration: configuration)
        let decoder = JSONDecoder()
        let server = try await decoder.decode(AuthorizationServer.self, from: authorization)
        let metadata = try await decoder.decode(ProtectedResource.self, from: resource)
        guard server.issuer == issuer, metadata.resource == issuer + "/mcp",
              metadata.authorization_servers == [issuer] else {
            throw PublicSharingProofError.discoveryMismatch
        }
    }

    /// Waits until Cloudflare's own resolver answers for a fresh Instant Link host.
    /// Probing earlier makes the system resolver cache NXDOMAIN for over a minute,
    /// which outlasts the verification deadline. If DoH itself is unreachable,
    /// returns at once and lets normal verification report the failure.
    static func awaitPublication(origin: URL, timeout: TimeInterval = 60,
                                 configuration: URLSessionConfiguration = .ephemeral) async throws {
        struct Reply: Decodable { struct Answer: Decodable { let type: Int }; let Status: Int; let Answer: [Answer]? }
        guard let host = origin.host,
              var components = URLComponents(string: "https://cloudflare-dns.com/dns-query") else { return }
        components.queryItems = [URLQueryItem(name: "name", value: host), URLQueryItem(name: "type", value: "A")]
        guard let url = components.url else { return }
        let config = configuration.copy() as! URLSessionConfiguration
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 5
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.setValue("application/dns-json", forHTTPHeaderField: "Accept")
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try Task.checkCancellation()
            guard let (body, response) = try? await session.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let reply = try? JSONDecoder().decode(Reply.self, from: body) else { return }
            if reply.Status == 0, reply.Answer?.contains(where: { $0.type == 1 }) == true { return }
            try await Task.sleep(for: .seconds(1))
        }
    }

    private static func get(_ url: URL, timeout: TimeInterval, limit: Int,
                            configuration: URLSessionConfiguration = .ephemeral) async throws -> Data {
        guard timeout > 0 else { throw PublicSharingProofError.invalidChallenge }
        let config = configuration.copy() as! URLSessionConfiguration
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        let (body, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.url == url else {
            throw PublicSharingProofError.invalidResponse
        }
        guard http.statusCode == 200 else { throw PublicSharingProofError.httpStatus(http.statusCode) }
        guard http.expectedContentLength <= limit else { throw PublicSharingProofError.responseTooLarge }
        var bytes = Data()
        for try await byte in body {
            guard bytes.count < limit else { throw PublicSharingProofError.responseTooLarge }
            bytes.append(byte)
        }
        try Task.checkCancellation()
        return bytes
    }
}
