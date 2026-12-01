import Foundation

struct StableRotation: Codable {
    let old: CloudflareProvider.Reservation
    var replacement: CloudflareProvider.Reservation
    var committed = false

    static func load(from directory: URL) throws -> Self? {
        let path = file(in: directory)
        guard FileManager.default.fileExists(atPath: path.path) else { return nil }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: path))
    }

    func save(in directory: URL) throws {
        try JSONEncoder().encode(self).write(to: Self.file(in: directory), options: .atomic)
    }

    var retained: CloudflareProvider.Reservation { committed ? replacement : old }
    var retired: CloudflareProvider.Reservation { committed ? old : replacement }

    func finish(in directory: URL, provider: CloudflareProvider) async throws {
        try await provider.setRoutes([retained], ca: directory.appendingPathComponent("origin-ca.pem"))
        try await provider.retireDNS(retired)
        try JSONEncoder().encode(retained).write(to: directory.appendingPathComponent("stable.json"), options: .atomic)
        try FileManager.default.removeItem(at: Self.file(in: directory))
    }

    private static func file(in directory: URL) -> URL {
        directory.appendingPathComponent("stable-rotation.json")
    }
}
