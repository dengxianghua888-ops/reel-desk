import Foundation
import Kernel

struct TranscriptStore {
    private let identity: FileIdentity
    private let work: URL
    let file: URL

    init(work: URL, identity: FileIdentity) {
        self.work = work
        self.identity = identity
        file = work.appendingPathComponent("transcripts", isDirectory: true)
            .appendingPathComponent(identity.fingerprint).appendingPathExtension("json")
    }

    private struct Snapshot {
        let work: FileHandle, directory: FileHandle, leaf: FileHandle
    }

    private func openSnapshot(in root: FileHandle?) throws -> Snapshot? {
        guard let root else { return nil }
        let directoryFD = openat(root.fileDescriptor, "transcripts", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        if directoryFD < 0 && errno == ENOENT { return nil }
        guard directoryFD >= 0 else { throw ioError("打开文字稿目录") }
        let directory = FileHandle(fileDescriptor: directoryFD, closeOnDealloc: true)
        defer { withExtendedLifetime(directory) {} }
        let fd = openat(directoryFD, file.lastPathComponent, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        if fd < 0 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw ioError("打开文字稿") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var attributes = stat()
        guard fstat(fd, &attributes) == 0, (attributes.st_mode & S_IFMT) == S_IFREG else {
            throw TranscriptionError.cache("文字稿不是普通文件：\(file.path)")
        }
        return Snapshot(work: root, directory: directory, leaf: handle)
    }

    func read(checkCancellation: () throws -> Void = {}) throws -> Transcript? {
        try read(access: TranscriptReadAccess(work: work), checkCancellation: checkCancellation)
    }

    func read(access: TranscriptReadAccess, checkCancellation: () throws -> Void) throws -> Transcript? {
        guard let snapshot = try access.withDirectory(openSnapshot) else { return nil }
        return try decode(snapshot) {
            try checkCancellation()
            try access.check()
        }
    }

    private func decode(_ snapshot: Snapshot, check: () throws -> Void) throws -> Transcript? {
        do {
            var data = Data()
            while true {
                try check()
                guard let chunk = try snapshot.leaf.read(upToCount: 256 * 1024), !chunk.isEmpty else { break }
                data.append(chunk)
            }
            try check()
            // 旧版本的当没有（重新转写）；比现在新的不认。
            let version = try JSONDecoder().decode(Version.self, from: data).version
            if version < Transcript.currentVersion { return nil }
            let transcript = try JSONDecoder().decode(Transcript.self, from: data)
            guard transcript.version == Transcript.currentVersion, transcript.fingerprint == identity.fingerprint else {
                throw TranscriptionError.cache("文字稿格式或指纹不符：\(file.path)")
            }
            // 只认指纹（抽样指纹里含文件大小），不比修改时间：同一个文件拷到别处、挪了位置，修改时间会变，
            // 内容没变就不用重转。原片在转写中途变了由 Transcriber.checkSource 拦。
            // 读方可能在另一请求 rename 后、fsync 前打开这个版本。
            try syncDirectories(snapshot.directory.fileDescriptor, snapshot.work.fileDescriptor)
            return transcript
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw TranscriptionError.cache("读不了 \(file.path)：\(error.localizedDescription)")
        }
    }

    func save(_ transcript: Transcript, beforePublish: () throws -> Void = {}) throws {
        // 同目录 rename 原子发布。目录的名字也要落盘，首次保存才不会丢整份缓存。
        let workFD = open(work.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard workFD >= 0 else { throw ioError("打开作品目录") }
        defer { close(workFD) }
        guard mkdirat(workFD, "transcripts", 0o700) == 0 || errno == EEXIST else { throw ioError("创建文字稿目录") }
        let directoryFD = openat(workFD, "transcripts", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directoryFD >= 0 else { throw ioError("打开文字稿目录") }
        defer { close(directoryFD) }

        let name = ".\(UUID().uuidString).tmp"
        let fd = openat(directoryFD, name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ioError("创建临时文字稿") }
        defer { unlinkat(directoryFD, name, 0) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: JSONEncoder().encode(transcript))
        guard fsync(fd) == 0 else { throw ioError("落盘文字稿") }
        try handle.close()

        guard URL(fileURLWithPath: identity.path).resolvingSymlinksInPath() != file.resolvingSymlinksInPath() else {
            throw TranscriptionError.cache("文字稿路径与原片相同")
        }
        try beforePublish()
        guard renameat(directoryFD, name, directoryFD, file.lastPathComponent) == 0 else {
            throw ioError("发布文字稿")
        }
        try syncDirectories(directoryFD, workFD)
    }

    private struct Version: Decodable { let version: Int }

    private func syncDirectories(_ directoryFD: Int32, _ workFD: Int32) throws {
        guard fsync(directoryFD) == 0, fsync(workFD) == 0 else { throw ioError("落盘作品目录") }
    }

    private func ioError(_ step: String) -> TranscriptionError {
        .cache("\(step)失败：\(String(cString: strerror(errno)))")
    }
}
