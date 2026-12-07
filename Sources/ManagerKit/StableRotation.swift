import Foundation

struct StableRotation: Codable {
    let old: CloudflareProvider.Reservation
    var replacement: CloudflareProvider.Reservation
    var committed = false
    var intent: Cutover?

    struct Cutover: Codable {
        let instance: String
        let previous: String
        let candidate: String
    }

    mutating func reconcile(instance: String, snapshot: PublicSharingReply?) -> Bool {
        guard let intent else { return true }
        // A restarted core cannot prove the old route survived. Keep the candidate
        // so an already-retired hostname can never become the saved route again.
        if instance != intent.instance {
            committed = true
        } else if let snapshot, ["online", "suspended"].contains(snapshot.state ?? ""),
                  snapshot.generation == intent.previous {
            committed = false
        } else if let snapshot,
                  snapshot.state == "off" || (["online", "suspended"].contains(snapshot.state ?? "") &&
                                              snapshot.generation == intent.candidate) {
            committed = true
        } else {
            return false
        }
        self.intent = nil
        return true
    }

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

    @MainActor func finish(in directory: URL, provider: CloudflareProvider) async throws {
        guard intent == nil else { throw PublicSharingIPCError.interrupted }
        let ca = directory.appendingPathComponent("origin-ca.pem")
        try await provider.verifyConfiguration(retained, alternate: [old, replacement], ca: ca)
        try await provider.setRoutes([retained], ca: ca)
        try await provider.retireDNS(retired)
        try provider.authorization()
        try JSONEncoder().encode(retained).write(to: directory.appendingPathComponent("stable.json"), options: .atomic)
        try FileManager.default.removeItem(at: Self.file(in: directory))
    }

    private static func file(in directory: URL) -> URL {
        directory.appendingPathComponent("stable-rotation.json")
    }
}
