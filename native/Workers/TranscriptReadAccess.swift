import Foundation

/// 每打开一次作品创建一个读取代次。持有该作品的目录句柄，撤场时撤销。
public final class TranscriptReadAccess: @unchecked Sendable {
    let work: URL
    private let lock = NSLock()
    private enum State {
        case active(FileHandle?), revoked
    }
    private var state: State

    public convenience init(work: URL) throws {
        let fd = open(work.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 || errno == ENOENT else {
            throw TranscriptionError.cache("打开作品目录失败：" + String(cString: strerror(errno)))
        }
        self.init(work: work, directory: fd < 0 ? nil : FileHandle(fileDescriptor: fd, closeOnDealloc: true))
    }

    init(work: URL, directory: FileHandle?) {
        self.work = work
        state = .active(directory)
    }

    public func revoke() {
        lock.withLock { state = .revoked }
    }

    func check() throws {
        try lock.withLock {
            guard case .active = state else { throw CancellationError() }
        }
    }

    /// 锁内只打开本代的缓存对象。读正文、解码、同步目录均不持锁。
    func withDirectory<Value>(_ acquire: (FileHandle?) throws -> Value) throws -> Value {
        try lock.withLock {
            guard case let .active(directory) = state else { throw CancellationError() }
            return try acquire(directory)
        }
    }

    /// 未命中和读错也属于发起读取的代次，在异步工作结束后统一复核。
    func read<Value: Sendable>(_ operation: @Sendable () async throws -> Value) async throws -> Value {
        let result: Result<Value, Error>
        do { result = .success(try await operation()) }
        catch { result = .failure(error) }
        try Task.checkCancellation()
        try check()
        return try result.get()
    }
}
