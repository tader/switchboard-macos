import Darwin
import Foundation

/// PID alone is never ownership evidence. Start time survives exec and separates
/// a connector from an unrelated process that later receives the same PID.
struct OwnedProcess: Codable, Equatable {
    let pid: Int32
    let seconds: UInt64
    let microseconds: UInt64
    let uid: UInt32

    static func read(_ pid: Int32) -> Self? {
        var info = proc_bsdinfo()
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout.size(ofValue: info))) == MemoryLayout.size(ofValue: info),
              info.pbi_uid == getuid() else { return nil }
        return Self(pid: pid, seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec, uid: info.pbi_uid)
    }
    var exited: Bool {
        if let current = Self.read(pid) {
            if current != self { return true }
            var info = proc_bsdinfo()
            let size = MemoryLayout.size(ofValue: info)
            return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(size)) == size && info.pbi_status == SZOMB
        }
        return kill(pid, 0) == -1 && errno == ESRCH
    }
    func signal(_ value: Int32) {
        guard Self.read(pid) == self, !exited else { return }
        _ = kill(pid, value)
    }
    static func arguments(_ pid: Int32) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &bytes, &size, nil, 0) == 0 else { return nil }
        let count = bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        var index = 4
        while index < size && bytes[index] != 0 { index += 1 }
        while index < size && bytes[index] == 0 { index += 1 }
        var result: [String] = []
        for _ in 0..<max(0, count) {
            let start = index
            while index < size && bytes[index] != 0 { index += 1 }
            result.append(String(decoding: bytes[start..<index], as: UTF8.self))
            index += 1
            if index >= size { break }
        }
        return result
    }
    static func all() throws -> [Self] {
        let size = proc_listallpids(nil, 0)
        guard size > 0 else { throw POSIXError(.EIO) }
        var pids = [Int32](repeating: 0, count: Int(size) + 128)
        let count = proc_listallpids(&pids, Int32(pids.count * 4))
        guard count > 0, count < pids.count else { throw POSIXError(.EIO) }
        return pids.prefix(Int(count)).compactMap { read($0) }
    }
}

struct ConnectorOwnership: Codable {
    var supervisor: OwnedProcess?
    var connector: OwnedProcess?
    var authorized = false
    var recovered: [OwnedProcess] = []

    static func file(_ run: URL) -> URL { run.appendingPathComponent("ownership.json") }
    func save(_ run: URL) throws { try DurableFile.write(JSONEncoder().encode(self), Self.file(run)) }

    /// Intent is persisted before spawn. If the manager dies before obtaining a
    /// handle, recover only processes carrying this installation's unique run path.
    @MainActor static func recover(_ run: URL) async -> Bool {
        do {
            var owned = try JSONDecoder().decode(Self.self, from: Data(contentsOf: file(run)))
            let candidates = try OwnedProcess.all().filter { process in
                guard let args = OwnedProcess.arguments(process.pid), let executable = args.first else { return false }
                let isSupervisor = ["/bin/bash", "/bin/sh"].contains(executable) &&
                    (args.contains("switchboard-cloudflared") || args.contains("switchboard-connector"))
                let installedHelper = run.deletingLastPathComponent().appendingPathComponent(URL(fileURLWithPath: executable).lastPathComponent)
                let isHelper = executable.hasPrefix("/") && URL(fileURLWithPath: executable).lastPathComponent.hasPrefix("cloudflared-") &&
                    URL(fileURLWithPath: executable).resolvingSymlinksInPath().path == installedHelper.resolvingSymlinksInPath().path
                guard isSupervisor || isHelper else { return false }
                let paths = [run, run.appendingPathComponent("config.yml"), run.appendingPathComponent("connector-token")]
                    .map { $0.standardizedFileURL.resolvingSymlinksInPath().path }
                return args.contains { argument in
                    argument.hasPrefix("/") && paths.contains(URL(fileURLWithPath: argument).standardizedFileURL.resolvingSymlinksInPath().path)
                }
            }
            let known = [owned.supervisor, owned.connector].compactMap { $0 } + owned.recovered
            let identities = Array(SetIdentity(known + candidates).values)
            // Capture recovered creation identities before signalling anything.
            if owned.supervisor == nil { owned.supervisor = candidates.first }
            owned.recovered = identities
            // Persistence failure must not prevent an already identified owned
            // process from being stopped. Keep recovery pending for a retry.
            let saved: Bool
            do { try owned.save(run); saved = true } catch { saved = false }
            identities.forEach { $0.signal(SIGTERM) }
            for _ in 0..<40 {
                if identities.allSatisfy(\.exited) { return saved }
                try? await Task.sleep(for: .milliseconds(100))
            }
            identities.forEach { $0.signal(SIGKILL) }
            for _ in 0..<10 {
                if identities.allSatisfy(\.exited) { return saved }
                try? await Task.sleep(for: .milliseconds(100))
            }
            return saved && identities.allSatisfy(\.exited)
        } catch { return false }
    }
    private struct SetIdentity {
        var values: [OwnedProcess] = []
        init(_ identities: [OwnedProcess]) { for identity in identities where !values.contains(identity) { values.append(identity) } }
    }
}
