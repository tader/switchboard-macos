import CryptoKit
import Foundation
import Security

struct SharingIdentity: Codable, Sendable {
    static let serverName = "switchboard-origin.internal"
    let certificate: String
    let privateKey: String

    func matches(fingerprint: String) -> Bool {
        let pemBody = certificate.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("-----") }.joined()
        guard let der = Data(base64Encoded: pemBody) else { return false }
        let digest = SHA256.hash(data: der).map { String(format: "%02X", $0) }.joined(separator: ":")
        return digest == fingerprint
    }

    static func loadOrCreate(dataPath: String, scratch: URL) throws -> SharingIdentity {
        let resolved = URL(fileURLWithPath: dataPath).resolvingSymlinksInPath().standardizedFileURL.path
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "nl.tader.Switchboard.public-ingress",
            kSecAttrAccount as String: resolved
        ]
        if let identity = try load(query) { return identity }
        let identity = try generate(in: scratch)
        var addition = query
        addition[kSecValueData as String] = try JSONEncoder().encode(identity)
        let result = SecItemAdd(addition as CFDictionary, nil)
        if result == errSecDuplicateItem, let existing = try load(query) { return existing }
        guard result == errSecSuccess else {
            throw ManagerError.invalid("Could not save the public sharing identity in Keychain.")
        }
        return identity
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
            "-pkeyopt", "ec_paramgen_curve:prime256v1", "-days", "3650",
            "-config", config.path, "-out", certificate.path, "-keyout", privateKey.path
        ])
        return try Self(certificate: String(contentsOf: certificate, encoding: .utf8),
                        privateKey: String(contentsOf: privateKey, encoding: .utf8))
    }
}
