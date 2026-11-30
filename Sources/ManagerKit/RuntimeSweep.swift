import Darwin
import Foundation

/// Filesystem mutation is confined to literal children of pinned directories.
final class RuntimeSweep {
    enum Failure: Error { case unsafe, system(Int32) }
    let fd: Int32
    let info: stat
    let volume: statfs

    init(path: String, parent: RuntimeSweep? = nil) throws {
        if parent != nil, path != "." {
            guard Self.literal(path) else { throw Failure.unsafe }
        }
        let opened = openat(parent?.fd ?? AT_FDCWD, path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard opened >= 0 else { throw Failure.system(errno) }
        var status = stat(), filesystem = statfs()
        guard fstat(opened, &status) == 0, fstatfs(opened, &filesystem) == 0 else {
            let error = errno
            close(opened)
            throw Failure.system(error)
        }
        if let parent, status.st_dev != parent.info.st_dev ||
            withUnsafeBytes(of: filesystem.f_fsid, { Array($0) }) !=
                withUnsafeBytes(of: parent.volume.f_fsid, { Array($0) }) ||
            Self.mountName(filesystem) != Self.mountName(parent.volume) {
            close(opened)
            throw Failure.unsafe
        }
        fd = opened
        info = status
        volume = filesystem
    }

    private static func mountName(_ filesystem: statfs) -> String {
        withUnsafeBytes(of: filesystem.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    deinit { close(fd) }

    static func identity(_ info: stat) -> String {
        "\(info.st_dev):\(info.st_ino):\(info.st_birthtimespec.tv_sec):\(info.st_birthtimespec.tv_nsec)"
    }

    private static func literal(_ name: String) -> Bool {
        !name.isEmpty && !name.contains("/") && !name.contains("\0") && name != "." && name != ".."
    }

    func entry(_ name: String) throws -> stat? {
        guard Self.literal(name) else { throw Failure.unsafe }
        var value = stat()
        if fstatat(fd, name, &value, AT_SYMLINK_NOFOLLOW) == 0 { return value }
        if errno == ENOENT { return nil }
        throw Failure.system(errno)
    }

    func caseSensitive() throws -> Bool {
        let value = fpathconf(fd, _PC_CASE_SENSITIVE)
        guard value >= 0 else { throw Failure.unsafe }
        return value != 0
    }

    func names() throws -> [String] {
        let handle = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard handle >= 0 else { throw Failure.system(errno) }
        guard let stream = fdopendir(handle) else {
            let error = errno
            close(handle)
            throw Failure.system(error)
        }
        defer { closedir(stream) }
        var result: [String] = []
        while true {
            errno = 0
            guard let next = readdir(stream) else {
                if errno != 0 { throw Failure.system(errno) }
                return result
            }
            let name = withUnsafeBytes(of: next.pointee.d_name) {
                String(bytes: $0.prefix(Int(next.pointee.d_namlen)), encoding: .utf8)
            }
            guard let name else { throw Failure.unsafe }
            if name != ".", name != ".." { result.append(name) }
        }
    }

    func remove(_ name: String, expecting identity: String) throws {
        guard let value = try entry(name) else { return }
        guard Self.identity(value) == identity else { throw Failure.unsafe }
        let directory = value.st_mode & S_IFMT == S_IFDIR
        if directory {
            let child = try RuntimeSweep(path: name, parent: self)
            guard Self.identity(child.info) == identity else { throw Failure.unsafe }
            var failure: Error?
            for member in try child.names() {
                do {
                    if let status = try child.entry(member) {
                        try child.remove(member, expecting: Self.identity(status))
                    }
                } catch { failure = error }
            }
            if let failure { throw failure }
        }
        guard let current = try entry(name) else { return }
        guard Self.identity(current) == identity else { throw Failure.unsafe }
        if unlinkat(fd, name, directory ? AT_REMOVEDIR : 0) != 0, errno != ENOENT {
            throw Failure.system(errno)
        }
    }
}
