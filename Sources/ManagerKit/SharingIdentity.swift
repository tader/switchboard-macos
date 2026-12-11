import CryptoKit
import Foundation
import Security

struct SharingIdentity: Codable, Sendable {
    static let serverName = "switchboard-origin.internal"
    let certificate: String
    let privateKey: String

    func matches(fingerprint: String) -> Bool { fingerprint256 == fingerprint }

    /// Same form as Node's X509Certificate.fingerprint256.
    var fingerprint256: String? {
        let pemBody = certificate.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("-----") }.joined()
        guard let der = Data(base64Encoded: pemBody) else { return nil }
        return SHA256.hash(data: der).map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    /// Go's x509 parser, used by cloudflared, accepts only named-curve EC keys.
    var usesNamedCurve: Bool {
        let pemBody = certificate.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("-----") }.joined()
        guard let der = Data(base64Encoded: pemBody) else { return false }
        let prime256v1: [UInt8] = [0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07]
        return der.range(of: Data(prime256v1)) != nil
    }

    static func loadOrCreate(dataPath: String, scratch: URL) throws -> SharingIdentity {
        let resolved = URL(fileURLWithPath: dataPath).resolvingSymlinksInPath().standardizedFileURL.path
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "nl.tader.Switchboard.public-ingress",
            kSecAttrAccount as String: resolved
        ]
        let stored = try load(query)
        if let stored, stored.usesNamedCurve { return stored }
        let identity = try generate(in: scratch)
        let data = try JSONEncoder().encode(identity)
        if let stored {
            // Earlier identities used explicit EC parameters, which cloudflared (Go) cannot parse.
            try repinStableEndpoint(dataPath: resolved, from: stored, to: identity)
            let result = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            guard result == errSecSuccess else {
                throw ManagerError.invalid("Could not save the public sharing identity in Keychain.")
            }
            return identity
        }
        var addition = query
        addition[kSecValueData as String] = data
        let result = SecItemAdd(addition as CFDictionary, nil)
        if result == errSecDuplicateItem, let existing = try load(query), existing.usesNamedCurve { return existing }
        guard result == errSecSuccess else {
            throw ManagerError.invalid("Could not save the public sharing identity in Keychain.")
        }
        return identity
    }

    /// The core pins the Stable listener to a port and certificate fingerprint. Keep the port,
    /// which the Cloudflare route and saved endpoint use, and move the pin to the replacement.
    static func repinStableEndpoint(dataPath: String, from old: SharingIdentity, to new: SharingIdentity) throws {
        let file = URL(fileURLWithPath: dataPath).appendingPathComponent("public-ingress.json")
        guard let bytes = try? Data(contentsOf: file),
              let value = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              value.count == 3, value["version"] as? Int == 1, let port = value["port"] as? Int,
              let pinned = value["fingerprint256"] as? String, old.matches(fingerprint: pinned),
              let replacement = new.fingerprint256 else { return }
        let updated = try JSONSerialization.data(withJSONObject: ["version": 1, "port": port, "fingerprint256": replacement],
                                                 options: [.sortedKeys])
        try DurableFile.write(updated, file)
    }

    private static func load(_ query: [String: Any]) throws -> SharingIdentity? {
        var request = query
        request[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let bytes = item as? Data,
              let identity = try? JSONDecoder().decode(Self.self, from: bytes) else {
            throw ManagerError.invalid("Could not read the public sharing identity. Check Keychain before retrying.")
        }
        return identity
    }

    static func generate(in scratch: URL) throws -> SharingIdentity {
        let certificate = scratch.appendingPathComponent("origin.pem")
        let privateKey = scratch.appendingPathComponent("origin.key")
        let config = scratch.appendingPathComponent("openssl.cnf")
        try """
        [req]
        distinguished_name = subject
        x509_extensions = extensions
        prompt = no
        [subject]
        CN = \(serverName)
        [extensions]
        subjectAltName = DNS:\(serverName)
        basicConstraints = critical,CA:TRUE,pathlen:0
        keyUsage = critical,digitalSignature,keyCertSign
        extendedKeyUsage = serverAuth
        """.write(to: config, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: privateKey) }
        try RuntimeInstaller.runTool("/usr/bin/openssl", [
            "req", "-new", "-x509", "-nodes", "-newkey", "ec",
            "-pkeyopt", "ec_paramgen_curve:prime256v1", "-pkeyopt", "ec_param_enc:named_curve", "-days", "3650",
            "-config", config.path, "-out", certificate.path, "-keyout", privateKey.path
        ])
        return try Self(certificate: String(contentsOf: certificate, encoding: .utf8),
                        privateKey: String(contentsOf: privateKey, encoding: .utf8))
    }
}
