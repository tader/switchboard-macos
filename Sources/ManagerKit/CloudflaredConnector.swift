import Foundation
import Darwin

@MainActor final class CloudflaredConnector {
    private static let supervise = """
    run_directory=$1
    shift
    cleanup() { /bin/rm -f -- "$run_directory/connector-token"; }
    trap cleanup EXIT
    /bin/bash -c '
        run_directory=$1; shift
        trap "exit 0" TERM HUP INT
        while [ ! -f "$run_directory/authorized" ]; do sleep .01; done
        exec "$@" </dev/null
    ' switchboard-connector "$run_directory" "$@" &
    child=$!
    echo "$child" > "$run_directory/child.pid"
    parent=$$
    stop() {
        trap '' TERM HUP INT
        if jobs -pr | /usr/bin/grep -qx "$child"; then kill -TERM "$child" 2>/dev/null; fi
        wait "$child" 2>/dev/null
        kill "$watcher" 2>/dev/null
        exit 0
    }
    trap stop TERM HUP INT
    exec 3<&0
    (IFS= read -r ignored || kill -TERM "$parent" 2>/dev/null) <&3 &
    exec 3<&-
    watcher=$!
    wait "$child"
    status=$?
    kill "$watcher" 2>/dev/null
    exit "$status"
    """

    private let process = Process()
    private let lease = Pipe()
    private let output = Pipe()
    private let directory: URL
    private var buffer = Data()
    private var ownership = ConnectorOwnership()
    enum RouteStatus: String { case unknown, applied, rejected }
    private(set) var routeStatus: RouteStatus = .unknown
    private(set) var registered = false
    private(set) var origin: URL?
    private(set) var invalidAnnouncement = false
    var onExit: (() -> Void)?
    var isRunning: Bool {
        process.isRunning || ownership.connector.map { !$0.exited } == true
    }

    init(helper: URL, directory: URL, ingress: URL, ca: URL, token: String? = nil) throws {
        self.directory = directory
        let config = directory.appendingPathComponent("config.yml")
        try "{}\n".write(to: config, atomically: true, encoding: .utf8)
        var arguments = ["tunnel", "--config", config.path, "--no-autoupdate", "--output", "json", "--metrics", "127.0.0.1:0"]
        if let token {
            let tokenFile = directory.appendingPathComponent("connector-token")
            guard FileManager.default.createFile(atPath: tokenFile.path, contents: Data(token.utf8),
                                                  attributes: [.posixPermissions: 0o600]) else {
                throw ManagerError.invalid("Could not save the private connector token file.")
            }
            arguments += ["run", "--token-file", tokenFile.path]
        } else {
            arguments += ["--url", ingress.absoluteString, "--origin-server-name", SharingIdentity.serverName,
                          "--origin-ca-pool", ca.path]
        }
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", Self.supervise, "switchboard-cloudflared", directory.path, helper.path] + arguments
        process.currentDirectoryURL = directory
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": directory.path]
        process.standardInput = lease
        process.standardOutput = output
        process.standardError = output
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let bytes = handle.availableData
            if bytes.isEmpty { handle.readabilityHandler = nil; return }
            Task { @MainActor [weak self] in self?.consume(bytes) }
        }
        process.terminationHandler = { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.output.fileHandleForReading.readabilityHandler = nil
                // Ownership evidence remains until both processes are observed exited.
                self.onExit?()
            }
        }
        try ownership.save(directory)
        try process.run()
        do {
            ownership.supervisor = OwnedProcess.read(process.processIdentifier)
            guard ownership.supervisor != nil else { throw PublicSharingIPCError.interrupted }
            try ownership.save(directory)
            for _ in 0..<100 {
                if let value = try? String(contentsOf: directory.appendingPathComponent("child.pid"), encoding: .utf8),
                   let pid = Int32(value.trimmingCharacters(in: .whitespacesAndNewlines)),
                   let identity = OwnedProcess.read(pid) {
                    ownership.connector = identity
                    break
                }
                usleep(10_000)
            }
            guard ownership.connector != nil else { throw PublicSharingIPCError.interrupted }
            ownership.authorized = true
            try ownership.save(directory)
            try DurableFile.write(Data(), directory.appendingPathComponent("authorized"))
        } catch {
            close()
            throw error
        }
    }

    private func consume(_ bytes: Data) {
        buffer.append(bytes)
        while let end = buffer.firstIndex(of: 10) {
            let line = Data(buffer.prefix(upTo: end))
            buffer.removeSubrange(...end)
            guard let log = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let message = log["message"] as? String else { continue }
            // Retain only fixed categories. Remote configuration logs can contain
            // local paths, hostnames and credentials; never persist the raw line.
            switch message {
            case "Registered tunnel connection": registered = true
            case "Updated to new configuration": routeStatus = .applied
            case "Failed to update ingress", "Failed to deserialize new configuration": routeStatus = .rejected
            default: break
            }
            guard let candidate = Self.announcement(message) else { continue }
            guard let parsed = try? PublicSharingProof.origin(candidate, mode: .instant),
                  origin == nil || origin == parsed else {
                invalidAnnouncement = true
                continue
            }
            origin = parsed
        }
        if buffer.count > 64 * 1024 {
            invalidAnnouncement = true
            buffer.removeAll()
        }
    }

    static func announcement(_ message: String) -> String? {
        let line = message.trimmingCharacters(in: .whitespaces)
        guard line.hasPrefix("|"), line.hasSuffix("|") else { return nil }
        let contents = line.dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
        return contents.hasPrefix("https://") ? contents : nil
    }

    func close() {
        try? lease.fileHandleForWriting.close()
        ownership.connector?.signal(SIGTERM)
        ownership.supervisor?.signal(SIGTERM)
    }

    func waitForExit() async -> Bool {
        close()
        for tick in 0..<50 {
            if tick == 30 { ownership.connector?.signal(SIGKILL) }
            if !isRunning { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return !isRunning
    }

    deinit {
        try? lease.fileHandleForWriting.close()
    }
}
