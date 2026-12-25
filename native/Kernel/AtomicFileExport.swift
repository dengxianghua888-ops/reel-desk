// 工程包和互通单文件共用：同卷暂存，先刷文件，排他改名，再刷父目录。
import Foundation

public enum AtomicFileExport {
    static func refuseExisting(_ file: String) throws {
        for p in [file, file + ".partial"] where FileManager.default.fileExists(atPath: p) {
            throw KernelError.invalid("「\(p)」已经有了，不覆盖")
        }
    }

    /// build 只写这次独占创建的文件，写完关句柄再返回。失败只清这次的暂存，不碰目标。
    public static func write<T>(to file: String, build: (String) throws -> T) throws -> T {
        try refuseExisting(file)
        return try writeAfterPreflight(to: file, creationError: { .io("创建「\($0)」失败：\(errnoText)") }, build: build)
    }

    /// 工程包在取快照前已预检。迟到的目标由排他改名报 .io，占不到暂存名沿用 .invalid。
    static func writeAfterPreflight<T>(to file: String,
                                       creationError: (String) -> KernelError = { .invalid("「\($0)」已经有了，不覆盖") },
                                       build: (String) throws -> T) throws -> T {
        let partial = file + ".partial"
        let fd = open(partial, O_WRONLY | O_CREAT | O_EXCL, 0o644)
        guard fd >= 0 else { throw creationError(partial) }
        close(fd)
        var renamed = false
        defer { if !renamed { unlink(partial) } }
        let value = try build(partial)
        try sync(partial)
        try publish(partial, to: file, renamed: &renamed)
        return value
    }

    /// build only writes inside this invocation's exclusive staging directory. Close all files before returning.
    public static func writeDirectory<T>(to directory: String, build: (String) throws -> T) throws -> T {
        try refuseExisting(directory)
        let partial = directory + ".partial"
        guard mkdir(partial, 0o700) == 0 else { throw KernelError.io("创建「\(partial)」失败：\(errnoText)") }
        var renamed = false
        defer { if !renamed { try? FileManager.default.removeItem(atPath: partial) } }
        let value = try build(partial)
        try syncTree(partial)
        try publish(partial, to: directory, renamed: &renamed)
        return value
    }

    static func syncTree(_ path: String) throws {
        var entry = stat()
        guard lstat(path, &entry) == 0 else { throw KernelError.io("打不开「\(path)」：\(errnoText)") }
        switch entry.st_mode & S_IFMT {
        case S_IFDIR:
            for name in try FileManager.default.contentsOfDirectory(atPath: path) {
                try syncTree(path + "/" + name)
            }
        case S_IFREG: break
        default: throw KernelError.invalid("「\(path)」不是普通文件或目录")
        }
        try sync(path)
    }

    private static func publish(_ partial: String, to file: String, renamed: inout Bool) throws {
        try renameExclusively(partial, to: file)
        // 改名后旧暂存名可能被别人重用。即使刷父目录失败，也不能再 unlink 那个名字。
        renamed = true
        let parent = (file as NSString).deletingLastPathComponent
        try sync(parent.isEmpty ? "." : parent)
    }

    private static var errnoText: String { String(cString: strerror(errno)) }

    static func renameExclusively(_ source: String, to destination: String) throws {
        guard renamex_np(source, destination, UInt32(RENAME_EXCL)) == 0 else {
            throw KernelError.io("改名成「\(destination)」失败：\(errnoText)")
        }
    }

    static func sync(_ path: String) throws {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { throw KernelError.io("打不开「\(path)」：\(errnoText)") }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw KernelError.io("「\(path)」落盘失败：\(errnoText)") }
    }
}
