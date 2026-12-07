import Foundation

struct StableSettingsChange: Codable {
    struct Probe: Codable {
        let name: String
        let marker: String
        var recordID: String?
    }

    let previous: CloudflareProvider.Reservation
    let version: UUID
    let provision: StableProvision?
    var probe: Probe?
    var remoteRetired: Bool? = nil

    static func load(from directory: URL) throws -> Self? {
        let file = directory.appendingPathComponent("stable-settings-change.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
    }

    func save(in directory: URL) throws {
        try JSONEncoder().encode(self).write(to: directory.appendingPathComponent("stable-settings-change.json"),
                                             options: .atomic)
    }

    static func finish(in directory: URL) throws {
        try FileManager.default.removeItem(at: directory.appendingPathComponent("stable-settings-change.json"))
    }
}
