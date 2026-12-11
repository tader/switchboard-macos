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
    private var outputTask: Task<Void, Never>?
    private var outputEnded = false
    private var processEnded = false
    private var exitDelivered = false
    private let instant: Bool
    private var ownership = ConnectorOwnership()
    private(set) var origin: URL?
    private(set) var invalidAnnouncement = false
    private(set) var rateLimited = false
    var hasExitDetails: Bool { processEnded && outputEnded }
    var failureMessage: String? {
        rateLimited ? "Cloudflare is limiting new Instant Link requests. Wait a few minutes, then try Start again." : nil
    }
    var onExit: (() -> Void)?
    var isRunning: Bool {
        process.isRunning || ownership.connector.map { !$0.exited } == true
    }

    init(helper: URL, directory: URL, ingress: URL, ca: URL, token: String? = nil) throws {
        self.directory = directory
        instant = token == nil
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
        let (stream, continuation) = AsyncStream<Data>.makeStream()
        output.fileHandleForReading.readabilityHandler = { handle in
            let bytes = handle.availableData
            if bytes.isEmpty {
                handle.readabilityHandler = nil
                continuation.finish()
            } else {
                continuation.yield(bytes)
            }
        }
        outputTask = Task { @MainActor [weak self] in
            for await bytes in stream { self?.consume(bytes) }
            guard let self, !Task.isCancelled else { return }
            // CLI failures can be plain text, without a final newline, even
            // when structured logging is selected.
            if !self.buffer.isEmpty { self.consume(Data([10])) }
            self.outputEnded = true
            self.deliverExit()
        }
        process.terminationHandler = { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.processEnded = true
                // Ownership evidence remains until both processes are observed exited.
                self.deliverExit()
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
            if instant, String(decoding: line, as: UTF8.self).range(
                of: #"^quick tunnel provisioning failed with status 429(?::|$)"#,
                options: .regularExpression) != nil {
                rateLimited = true
            }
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

    private func deliverExit() {
        guard processEnded, outputEnded, !exitDelivered else { return }
        exitDelivered = true
        onExit?()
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
        outputTask?.cancel()
        try? lease.fileHandleForWriting.close()
    }
}
