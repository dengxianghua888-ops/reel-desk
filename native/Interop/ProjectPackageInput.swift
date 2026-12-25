import Foundation
import Kernel

/// Pin the selected directory and open each whitelisted entry relative to its descriptor.
final class ProjectPackageInput {
    private let fd: Int32

    init(path: String) throws {
        fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw KernelError.invalid("无法打开工程包目录，须为实际目录") }
    }

    deinit { close(fd) }

    func names(limit: Int) throws -> Set<String> {
        let scan = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard scan >= 0 else { throw KernelError.io("无法复制工程包目录句柄") }
        guard let directory = fdopendir(scan) else {
            close(scan)
            throw KernelError.io("无法读取工程包目录")
        }
        defer { closedir(directory) }
        var names = Set<String>()
        while true {
            errno = 0
            guard let entry = readdir(directory) else {
                if errno != 0 { throw KernelError.io("无法列出工程包目录") }
                return names
            }
            let name = withUnsafeBytes(of: entry.pointee.d_name) { bytes in
                String(validatingCString: bytes.assumingMemoryBound(to: CChar.self).baseAddress!)
            }
            guard let name else { throw KernelError.invalid("工程包目录项名称无效") }
            if name == "." || name == ".." { continue }
            names.insert(name)
            guard names.count <= limit else { throw KernelError.invalid("工程包目录项超出上限") }
        }
    }

    func read(_ name: String, limit: Int, expected: Int? = nil) throws -> Data {
        let entry = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard entry >= 0 else { throw KernelError.invalid("无法打开工程包条目 \(name)，须为普通文件") }
        let file = FileHandle(fileDescriptor: entry, closeOnDealloc: true)
        var info = stat()
        guard fstat(entry, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw KernelError.invalid("\(name) 须为普通文件")
        }
        guard (1...Int64(limit)).contains(info.st_size), expected.map({ info.st_size == Int64($0) }) ?? true else {
            throw KernelError.invalid("\(name) 大小不符或超出上限")
        }
        var data = Data()
        while data.count <= limit, let chunk = try file.read(upToCount: min(64 * 1024, limit + 1 - data.count)), !chunk.isEmpty {
            data.append(chunk)
        }
        guard data.count == info.st_size else { throw KernelError.invalid("读取期间 \(name) 大小发生变化") }
        return data
    }
}
