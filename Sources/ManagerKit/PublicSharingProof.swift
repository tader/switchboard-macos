import Foundation

enum PublicSharingProofError: Error {
    case invalidOrigin, invalidChallenge, unexpectedResponse, discoveryMismatch
}

struct PublicSharingProof {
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

    static func verify(origin: URL, probe: String, expected: String, expiresAt: Date) async throws {
        guard let url = URL(string: probe), let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == "https", components.host == origin.host,
              components.port == nil, components.user == nil, components.password == nil, components.fragment == nil,
              components.percentEncodedPath == "/.well-known/switchboard-ingress-proof",
              let query = components.queryItems, query.count == 1, query[0].name == "challenge",
              let challenge = query[0].value, !challenge.isEmpty,
              !expected.isEmpty, expected.utf8.count <= 1024, expiresAt.timeIntervalSinceNow > 1 else {
            throw PublicSharingProofError.invalidChallenge
        }
        let bytes = try await get(url, timeout: min(8, expiresAt.timeIntervalSinceNow - 1), limit: 1024)
        guard Date() < expiresAt, bytes == Data(expected.utf8) else {
            throw PublicSharingProofError.unexpectedResponse
        }
    }

    static func verifyDiscovery(origin: URL) async throws {
        struct AuthorizationServer: Decodable { let issuer: String }
        struct ProtectedResource: Decodable { let resource: String; let authorization_servers: [String] }

        let issuer = origin.absoluteString
        let authorizationURL = origin.appending(path: ".well-known/oauth-authorization-server")
        let resourceURL = origin.appending(path: ".well-known/oauth-protected-resource/mcp")
        async let authorization = get(authorizationURL, timeout: 8, limit: 32_768)
        async let resource = get(resourceURL, timeout: 8, limit: 32_768)
        let decoder = JSONDecoder()
        let server = try await decoder.decode(AuthorizationServer.self, from: authorization)
        let metadata = try await decoder.decode(ProtectedResource.self, from: resource)
        guard server.issuer == issuer, metadata.resource == issuer + "/mcp",
              metadata.authorization_servers == [issuer] else {
            throw PublicSharingProofError.discoveryMismatch
        }
    }

    private static func get(_ url: URL, timeout: TimeInterval, limit: Int) async throws -> Data {
        guard timeout > 0 else { throw PublicSharingProofError.invalidChallenge }
        let config = URLSessionConfiguration.ephemeral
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
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url == url, http.expectedContentLength <= limit else {
            throw PublicSharingProofError.unexpectedResponse
        }
        var bytes = Data()
        for try await byte in body {
            guard bytes.count < limit else { throw PublicSharingProofError.unexpectedResponse }
            bytes.append(byte)
        }
        try Task.checkCancellation()
        return bytes
    }
}
