import Foundation
import CryptoKit

public struct RuntimeManifest: Codable, Equatable, Sendable {
    public let origin: String
    public let version: String
    public let revision: String
    public let `protocol`: Int
    public let platform: String
    public let arch: String
    public let archive: String
    public let sha256: String
    public func validate(version expectedVersion: String, revision expectedRevision: String, arch expectedArch: String) throws {
        guard arch == expectedArch else { throw ManagerError.invalid("Installed runtime architecture is \(arch); this app requires \(expectedArch). Reinstall Switchboard or choose another version.") }
        guard origin == "tader/switchboard" else { throw ManagerError.invalid("Runtime origin is invalid. Choose a published Switchboard version.") }
        guard `protocol` == 1 else { throw ManagerError.invalid("Runtime protocol is unsupported. Choose another compatible version.") }
        guard platform == "darwin" else { throw ManagerError.invalid("This runtime is not built for macOS. Reinstall Switchboard.") }
        guard origin == "tader/switchboard", version == expectedVersion, revision == expectedRevision, revision.range(of: "^[a-f0-9]{40}$", options: .regularExpression) != nil, `protocol` == 1, platform == "darwin", arch == expectedArch, ["arm64", "x64"].contains(arch), archive == "switchboard-runtime-darwin-\(arch).tar.gz", sha256.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil else { throw ManagerError.invalid("This release is not a compatible macOS runtime.") }
    }
}
public struct TransferProgress: Sendable {
    public let received: Int64
    public let total: Int64?
    public var stage: String? = nil
}
private final class TransferDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let report: (@Sendable (TransferProgress) -> Void)?
    init(_ report: (@Sendable (TransferProgress) -> Void)?) { self.report = report }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let url = request.url, (try? RuntimeInstaller.checkedURL(url)) != nil else { completionHandler(nil); return }
        var next = request
        // Redirect destinations never inherit a credential, even among trusted asset hosts.
        if !GitHubToken.isAPI(url) { next.setValue(nil, forHTTPHeaderField: "Authorization") }
        completionHandler(next)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        report?(TransferProgress(received: totalBytesWritten, total: totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil))
    }
}
public enum RuntimeInstaller {
    #if arch(arm64)
    public static let arch = "arm64"
    #else
    public static let arch = "x64"
    #endif
    static func checkedURL(_ url: URL) throws {
        guard url.scheme == "https", ["github.com", "api.github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"].contains(url.host ?? ""), url.user == nil, url.password == nil else { throw ManagerError.invalid("Untrusted release origin.") }
    }
    static func download(_ url: URL, progress: (@Sendable (TransferProgress) -> Void)? = nil) async throws -> Data {
        try checkedURL(url)
        let delegate = TransferDelegate(progress)
        let token = GitHubToken.isAPI(url) ? try GitHubToken.read() : nil
        let (file, response) = try await URLSession.shared.download(for: GitHubToken.request(url, token: token), delegate: delegate)
        defer { try? FileManager.default.removeItem(at: file) }
        if GitHubToken.isAPI(url), let http = response as? HTTPURLResponse, let error = GitHubToken.responseError(http) { throw error }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, let final = response.url else { throw ManagerError.invalid("The compatible runtime is not published yet. Try again after the core release finishes.") }
        try checkedURL(final)
        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size <= 512 * 1024 * 1024 else { throw ManagerError.invalid("Runtime download exceeds the size limit.") }
        try Task.checkCancellation()
        return try Data(contentsOf: file)
    }
    public static func install(statePath: String) async throws -> String {
        let releases = try await ReleaseCatalog.load()
        guard let release = releases.first(where: { !$0.prerelease && $0.available }) else { throw ManagerError.invalid("No compatible stable runtime is published yet.") }
        return try await install(release: release, statePath: statePath)
    }
    public static func install(release: RuntimeRelease, statePath: String, progress: (@Sendable (TransferProgress) -> Void)? = nil) async throws -> String {
        let commit = try JSONSerialization.jsonObject(with: await download(URL(string: "https://api.github.com/repos/tader/switchboard/commits/\(release.tag)")!)) as? [String: Any]
        guard let revision = commit?["sha"] as? String else { throw ManagerError.invalid("Cannot verify release revision.") }
        let base = "https://github.com/tader/switchboard/releases/download/\(release.tag)/"
        let metadata = try await download(URL(string: base + "runtime-darwin-\(arch).json")!)
        let manifest = try JSONDecoder().decode(RuntimeManifest.self, from: metadata)
        try manifest.validate(version: release.version, revision: revision, arch: arch)
        let archive = try await download(URL(string: base + manifest.archive)!, progress: progress)
        progress?(TransferProgress(received: 0, total: nil, stage: "Verifying and unpacking…"))
        return try extract(archive: archive, manifest: manifest, statePath: statePath, fresh: true, stageOnly: true)
    }
    public static func inspectTar(_ bytes: Data) throws {
        func string(_ offset: Int, _ count: Int) -> String { String(decoding: bytes[offset..<offset+count].prefix { $0 != 0 }, as: UTF8.self) }
        var at = 0, names = Set<String>()
        while at + 512 <= bytes.count {
            try Task.checkCancellation()
            if bytes[at..<at+512].allSatisfy({ $0 == 0 }) { return }
            let prefix = string(at+345,155), name = (prefix.isEmpty ? "" : prefix + "/") + string(at,100)
            let type = bytes[at+156]
            guard !name.isEmpty, !name.hasPrefix("/"), !name.contains("\\"), !name.split(separator: "/").contains(".."), [UInt8(0),48,53].contains(type), names.insert(name).inserted else { throw ManagerError.invalid("Unsafe runtime archive.") }
            guard let size = Int(string(at+124,12).trimmingCharacters(in: .whitespacesAndNewlines), radix: 8), size >= 0, size <= bytes.count else { throw ManagerError.invalid("Invalid archive size.") }
            at += 512 + ((size+511)/512)*512
        }
        throw ManagerError.invalid("Truncated runtime archive.")
    }
    public static func extract(archive: Data, manifest: RuntimeManifest, statePath: String, fresh: Bool = false, stageOnly: Bool = false) throws -> String {
        try Task.checkCancellation()
        try manifest.validate(version: manifest.version, revision: manifest.revision, arch: arch)
        let digest = SHA256.hash(data: archive).map { String(format: "%02x", $0) }.joined()
        guard digest == manifest.sha256 else { throw ManagerError.invalid("Runtime checksum mismatch.") }
        let state = URL(fileURLWithPath: statePath)
        let stagingRoot = state.appendingPathComponent(".runtime-staging")
        try FileManager.default.createDirectory(at: stagingRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let stateHandle = try RuntimeSweep(path: state.path)
        _ = try RuntimeSweep(path: ".runtime-staging", parent: stateHandle)
        let name = fresh ? "\(manifest.revision)-\(arch)-\(UUID().uuidString)" : manifest.revision
        let staging = stagingRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        var preserve = false
        let compressed = staging.appendingPathExtension("tar.gz")
        let unpacked = staging.appendingPathExtension("tar")
        defer { try? FileManager.default.removeItem(at: compressed); try? FileManager.default.removeItem(at: unpacked); if !preserve { try? FileManager.default.removeItem(at: staging) } }
        try archive.write(to: compressed)
        try runTool("/usr/bin/gzip", ["-dc", compressed.path], output: unpacked)
        let size = try unpacked.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size < 1024*1024*1024 else { throw ManagerError.invalid("Expanded runtime exceeds the size limit.") }
        try inspectTar(Data(contentsOf: unpacked, options: .mappedIfSafe))
        let staged = staging.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Task.checkCancellation()
        try runTool("/usr/bin/tar", ["-xf", unpacked.path, "-C", staged.path])
        let identity = try JSONSerialization.jsonObject(with: Data(contentsOf: staged.appendingPathComponent("build-info.json"))) as? [String: Any]
        let pkg = try JSONSerialization.jsonObject(with: Data(contentsOf: staged.appendingPathComponent("package.json"))) as? [String: Any]
        guard identity?["version"] as? String == manifest.version, identity?["revision"] as? String == manifest.revision, pkg?["version"] as? String == manifest.version, pkg?["managedUpgradeProtocol"] as? Int == 1, FileManager.default.isExecutableFile(atPath: staged.appendingPathComponent("bin/node").path) else { throw ManagerError.invalid("Runtime build identity mismatch.") }
        try Task.checkCancellation()
        try JSONEncoder().encode(manifest).write(to: staged.appendingPathComponent("runtime.json"))
        try Data().write(to: staged.appendingPathComponent(".prepared"))
        if stageOnly { preserve = true; return staged.path }
        let lease = RuntimeSelection()
        try lease.acquire(state.appendingPathComponent("controller-lease.db"))
        defer { withExtendedLifetime(lease) {} }
        return try publish(staged.path, state: state)
    }

    static func publish(_ runtime: String, state: URL) throws -> String {
        let source = URL(fileURLWithPath: runtime)
        let transaction = source.deletingLastPathComponent()
        guard transaction.deletingLastPathComponent().path == state.appendingPathComponent(".runtime-staging").path,
              UUID(uuidString: transaction.lastPathComponent) != nil else { return runtime }
        let releases = state.appendingPathComponent("releases")
        let root = try RuntimeSweep(path: state.path)
        if try root.entry("releases") == nil, mkdirat(root.fd, "releases", 0o700) != 0 {
            throw RuntimeSweep.Failure.system(errno)
        }
        let releasesHandle = try RuntimeSweep(path: "releases", parent: root)
        let staging = try RuntimeSweep(path: ".runtime-staging", parent: root)
        let transactionHandle = try RuntimeSweep(path: transaction.lastPathComponent, parent: staging)
        let name = source.lastPathComponent
        let destination = releases.appendingPathComponent(name)
        _ = try RuntimeSweep(path: name, parent: transactionHandle)
        if try releasesHandle.entry(name) != nil {
            _ = try RuntimeSweep(path: name, parent: releasesHandle)
            let saved = try Data(contentsOf: destination.appendingPathComponent("runtime.json"))
            guard try JSONDecoder().decode(RuntimeManifest.self, from: saved) == JSONDecoder().decode(RuntimeManifest.self, from: Data(contentsOf: source.appendingPathComponent("runtime.json"))),
                  FileManager.default.isExecutableFile(atPath: destination.appendingPathComponent("bin/node").path) else {
                throw ManagerError.invalid("The retained release has a different identity.")
            }
        } else {
            guard renameatx_np(transactionHandle.fd, name, releasesHandle.fd, name, UInt32(RENAME_EXCL)) == 0 else {
                throw RuntimeSweep.Failure.system(errno)
            }
            _ = fsync(releasesHandle.fd)
            _ = fsync(transactionHandle.fd)
        }
        return destination.path
    }

    static func discardStaging(_ runtime: String, state: String) {
        let transaction = URL(fileURLWithPath: runtime).deletingLastPathComponent()
        guard transaction.deletingLastPathComponent().path == URL(fileURLWithPath: state).appendingPathComponent(".runtime-staging").path,
              UUID(uuidString: transaction.lastPathComponent) != nil else { return }
        guard let root = try? RuntimeSweep(path: state),
              let staging = try? RuntimeSweep(path: ".runtime-staging", parent: root),
              let identity = try? staging.entry(transaction.lastPathComponent) else { return }
        try? staging.remove(transaction.lastPathComponent, expecting: RuntimeSweep.identity(identity))
    }
    static func runTool(_ executable: String, _ args: [String], output: URL? = nil) throws {
        let process = Process(); process.executableURL = URL(fileURLWithPath: executable); process.arguments = args
        process.standardError = FileHandle.nullDevice; process.standardOutput = FileHandle.nullDevice
        if let output {
            FileManager.default.createFile(atPath: output.path, contents: nil, attributes: [.posixPermissions: 0o600])
            let handle = try FileHandle(forWritingTo: output), pipe = Pipe(); process.standardOutput = pipe
            defer { try? handle.close() }
            try process.run()
            do {
                var count = 0
                while let bytes = try pipe.fileHandleForReading.read(upToCount: 1024*1024), !bytes.isEmpty {
                    try Task.checkCancellation(); count += bytes.count
                    guard count <= 1024*1024*1024 else { throw ManagerError.invalid("Expanded runtime exceeds the size limit.") }
                    try handle.write(contentsOf: bytes)
                }
                process.waitUntilExit()
            } catch { process.terminate(); process.waitUntilExit(); throw error }
        } else { try Task.checkCancellation(); try process.run(); process.waitUntilExit(); try Task.checkCancellation() }
        guard process.terminationStatus == 0 else { throw ManagerError.invalid("Could not unpack the runtime.") }
    }
}
