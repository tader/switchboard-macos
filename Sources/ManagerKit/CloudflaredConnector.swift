import Foundation

@MainActor final class CloudflaredConnector {
    private static let supervise = """
    run_directory=$1
    shift
    cleanup() { /bin/rm -f -- "$run_directory/connector-token"; }
    trap cleanup EXIT
    "$@" </dev/null &
    child=$!
    parent=$$
    stop() {
        trap '' TERM HUP INT
        kill -TERM "$child" 2>/dev/null
        (sleep 3; kill -KILL "$child" 2>/dev/null) &
        killer=$!
        wait "$child" 2>/dev/null
        kill "$killer" 2>/dev/null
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
    private(set) var origin: URL?
    private(set) var invalidAnnouncement = false
    var onExit: (() -> Void)?
    var isRunning: Bool { process.isRunning }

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
                try? FileManager.default.removeItem(at: self.directory)
                self.onExit?()
            }
        }
        try process.run()
    }

    private func consume(_ bytes: Data) {
        buffer.append(bytes)
        while let end = buffer.firstIndex(of: 10) {
            let line = Data(buffer.prefix(upTo: end))
            buffer.removeSubrange(...end)
            guard let log = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let message = log["message"] as? String,
                  let candidate = Self.announcement(message) else { continue }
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
    }

    func waitForExit() async -> Bool {
        close()
        for _ in 0..<50 {
            if !process.isRunning { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return !process.isRunning
    }

    deinit {
        try? lease.fileHandleForWriting.close()
    }
}
