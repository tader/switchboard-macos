import Foundation

struct StableProvision: Codable, Equatable {
    let account: String
    let zone: String
    let domain: String
    let name: String
    let ingress: String

    init(zone: CloudflareProvider.Zone, ingress: URL) {
        account = zone.account
        self.zone = zone.id
        domain = zone.domain
        name = "switchboard-" + UUID().uuidString.lowercased()
        self.ingress = ingress.absoluteString
    }

    func matches(zone: CloudflareProvider.Zone, ingress: URL) -> Bool {
        guard name.hasPrefix("switchboard-"),
              UUID(uuidString: String(name.dropFirst("switchboard-".count))) != nil else { return false }
        return account == zone.account && self.zone == zone.id &&
            domain == zone.domain && self.ingress == ingress.absoluteString
    }

    static func load(from directory: URL) throws -> Self? {
        let path = file(in: directory)
        guard FileManager.default.fileExists(atPath: path.path) else { return nil }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: path))
    }

    func save(in directory: URL) throws {
        try JSONEncoder().encode(self).write(to: Self.file(in: directory), options: .atomic)
    }

    static func finish(in directory: URL) throws {
        try FileManager.default.removeItem(at: file(in: directory))
    }

    private static func file(in directory: URL) -> URL {
        directory.appendingPathComponent("stable-provision.json")
    }
}
