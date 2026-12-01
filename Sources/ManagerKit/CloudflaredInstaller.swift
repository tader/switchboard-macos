import CryptoKit
import Darwin
import Foundation

enum CloudflaredInstaller {
    static let version = "2026.11.2"

    private struct Pin {
        let architecture: String
        let byteCount: Int
        let archiveSHA256: String
        let executableSHA256: String

        var url: URL {
            URL(string: "https://github.com/cloudflare/cloudflared/releases/download/\(version)/cloudflared-darwin-\(architecture).tgz")!
        }
    }

    #if arch(arm64)
    private static let pin = Pin(architecture: "arm64", byteCount: 19_889_939,
        archiveSHA256: "f6d58eeec91ad1ec5fd1f7e4a587303772929b2625be5d24068033851c36ff55",
        executableSHA256: "8654fbdc9057f3e13e95f7892f417f8643113bee1b91ee2388fd0acb05210d55")
    #elseif arch(x86_64)
    private static let pin = Pin(architecture: "amd64", byteCount: 21_885_875,
        archiveSHA256: "6153d9ec629174882a3adbff2f7dc5a24b4f3bdd7ccc38eaa84fba26eb890311",
        executableSHA256: "870dc2094f98befdd993c455234562be4eee51f8fca6e2e356df4579fa7e6766")
    #endif

    static func hasInstalledHelper(in directory: URL) -> Bool {
        FileManager.default.isExecutableFile(atPath: directory.appendingPathComponent("cloudflared-\(version)-\(pin.architecture)").path)
    }

    static func install(in directory: URL, fixtureArchive: URL? = nil) async throws -> URL {
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let target = directory.appendingPathComponent("cloudflared-\(version)-\(pin.architecture)")
        if (try? verify(target)) != nil { return target }

        let staging = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: staging) }
        let archive = staging.appendingPathComponent("cloudflared.tgz")
        if let fixtureArchive {
            try files.copyItem(at: fixtureArchive, to: archive)
        } else {
            var request = URLRequest(url: pin.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
            request.httpShouldHandleCookies = false
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForResource = 120
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }
            let (download, response) = try await session.download(for: request)
            defer { try? files.removeItem(at: download) }
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  http.url?.scheme == "https" else {
                throw ManagerError.invalid("Could not download the pinned Cloudflare helper.")
            }
            try files.copyItem(at: download, to: archive)
        }
        try Task.checkCancellation()
        guard try archive.resourceValues(forKeys: [.fileSizeKey]).fileSize == pin.byteCount,
              try digest(archive) == pin.archiveSHA256 else {
            throw ManagerError.invalid("The Cloudflare helper download failed integrity verification.")
        }
        let stagedHelper = staging.appendingPathComponent("cloudflared")
        try RuntimeInstaller.runTool("/usr/bin/tar", ["-xzOf", archive.path, "cloudflared"], output: stagedHelper)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stagedHelper.path)
        try verify(stagedHelper)
        try Task.checkCancellation()
        guard rename(stagedHelper.path, target.path) == 0 else {
            throw ManagerError.invalid("Could not install the verified Cloudflare helper.")
        }
        return target
    }

    private static func digest(_ url: URL) throws -> String {
        let bytes = try Data(contentsOf: url, options: .mappedIfSafe)
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    private static func verify(_ executable: URL) throws {
        let values = try executable.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink == false, let size = values.fileSize,
              size < 100 * 1024 * 1024, FileManager.default.isExecutableFile(atPath: executable.path),
              try digest(executable) == pin.executableSHA256 else {
            throw ManagerError.invalid("The Cloudflare helper executable failed integrity verification.")
        }

        let process = Process(), pipe = Pipe()
        process.executableURL = executable
        process.arguments = ["--version"]
        process.environment = ["PATH": "/usr/bin:/bin"]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let words = String(decoding: output, as: UTF8.self).split(whereSeparator: \.isWhitespace)
        guard process.terminationStatus == 0, words.prefix(3).map(String.init) == ["cloudflared", "version", version] else {
            throw ManagerError.invalid("The Cloudflare helper reported an unexpected version.")
        }
    }
}
