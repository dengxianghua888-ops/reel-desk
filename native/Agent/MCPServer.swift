// 应用进程里的 MCP 服务，挂在本机 Unix 套接字上：不是 HTTP，不起第二个常驻进程（不变量第 3 条）。
// 外接 Agent 经 stdio 小桥（Bridge/）连进来，一行一条 JSON。
//
// - 一条连接一条线程：按行读请求，一条处理完、回复写出去才读下一条（一次连接内串行）。多条连接可以
//   同时在线；命令在内核那边排队串行执行。
// - 套接字文件权限 0600（上一级目录没有就建成 0700），接连接时再用 getpeereid 核对对方是本用户。
// - 连接线程把请求交给 Swift 并发线程池执行（内核的 Engine 是 actor），在线程上等结果；所以应用里
//   别在并发线程池里阻塞等待，不然 Agent 的命令会排不上。
// - 单实例：start 时套接字能连上，说明已有一个应用在服务，报错；连不上的残留套接字文件删掉；
//   路径上要是别的文件就报错，不删。
// - stop：不再接新连接，关掉所有连接（小桥随之退出），删掉自己建的套接字文件。正在执行的命令照常
//   做完、落盘，只是回复写不出去了。
import Darwin
import Foundation

public struct RequestTiming: Sendable {
    public let method: String
    public let tool: String?
    /// 从读到这条请求的字节，到回复写完，纳秒。
    public let nanoseconds: UInt64
}

public enum MCPServerError: Error, Equatable, CustomStringConvertible {
    case pathTooLong(String)
    case alreadyRunning(String)
    case occupied(String)
    case alreadyStarted
    case system(call: String, errno: Int32)

    public var description: String {
        switch self {
        case .pathTooLong(let p): return "套接字路径为空或超过 \(UnixSocket.maxPathBytes) 字节：\(p)"
        case .alreadyRunning(let p): return "已有一个剪辑 Agent 在 \(p) 上服务"
        case .occupied(let p): return "套接字路径上是别的文件，没有动它：\(p)"
        case .alreadyStarted: return "MCP 服务已经在运行"
        case .system(let call, let e): return "\(call) 失败：\(String(cString: strerror(e)))"
        }
    }
}

public final class MCPServer: @unchecked Sendable {
    public let tools: AgentTools
    public let identity: ServerIdentity
    /// 同时在线的连接上限，超了新连接直接关掉。
    public static let maxConnections = 32
    /// 一行请求的上限。
    public static let maxLineBytes = 16 << 20

    private let observer: (@Sendable (RequestTiming) -> Void)?
    private let lock = NSLock()
    // 以下都在 lock 里读写。
    private var listenFd: Int32 = -1
    private var wakeFd: Int32 = -1
    private var acceptDone: DispatchSemaphore?
    private var path: String?
    private var inode: ino_t = 0
    private var connections: [Int: Int32] = [:]
    private var nextConnection = 0

    /// `observer` 在每条带 id 的请求回复写完后调用（在连接线程上），给计时和诊断用。
    public init(tools: AgentTools, identity: ServerIdentity = .standard,
                observer: (@Sendable (RequestTiming) -> Void)? = nil) {
        self.tools = tools
        self.identity = identity
        self.observer = observer
    }

    deinit { stop() }

    public var socketPath: String? { lock.withLock { path } }
    public var connectionCount: Int { lock.withLock { connections.count } }

    // MARK: 启停

    public func start(socketPath: String) throws {
        try lock.withLock {
            guard listenFd < 0 else { throw MCPServerError.alreadyStarted }
            guard let addr = UnixSocket.address(socketPath) else { throw MCPServerError.pathTooLong(socketPath) }
            let probe = UnixSocket.connect(socketPath)
            if probe >= 0 {
                close(probe)
                throw MCPServerError.alreadyRunning(socketPath)
            }
            var st = stat()
            if lstat(socketPath, &st) == 0 {
                guard st.st_mode & S_IFMT == S_IFSOCK else { throw MCPServerError.occupied(socketPath) }
                unlink(socketPath)
            }

            // 上一级目录没有就建（只有本用户能进）；已经有就不动。
            let parent = (socketPath as NSString).deletingLastPathComponent
            if !parent.isEmpty { mkdir(parent, 0o700) }

            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw MCPServerError.system(call: "socket", errno: errno) }
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            func fail(_ call: String) -> MCPServerError {
                let e = errno
                close(fd)
                return .system(call: call, errno: e)
            }
            guard UnixSocket.withAddress(addr, { bind(fd, $0, $1) }) == 0 else { throw fail("bind") }
            guard chmod(socketPath, 0o600) == 0, lstat(socketPath, &st) == 0 else {
                unlink(socketPath)
                throw fail("chmod")
            }
            guard listen(fd, 16) == 0 else {
                unlink(socketPath)
                throw fail("listen")
            }
            var pipeFds: [Int32] = [-1, -1]
            guard pipe(&pipeFds) == 0 else {
                unlink(socketPath)
                throw fail("pipe")
            }
            for p in pipeFds { _ = fcntl(p, F_SETFD, FD_CLOEXEC) }

            let done = DispatchSemaphore(value: 0)
            listenFd = fd
            wakeFd = pipeFds[1]
            acceptDone = done
            path = socketPath
            inode = st.st_ino
            let wakeRead = pipeFds[0]
            let thread = Thread { [self] in acceptLoop(listen: fd, wake: wakeRead, done: done) }
            thread.name = "MCP 接连接"
            thread.start()
        }
    }

    public func stop() {
        let stopped: (wake: Int32, done: DispatchSemaphore, path: String, inode: ino_t)? = lock.withLock {
            guard listenFd >= 0, let acceptDone, let path else { return nil }
            listenFd = -1
            defer { wakeFd = -1; self.acceptDone = nil; self.path = nil }
            return (wakeFd, acceptDone, path, inode)
        }
        guard let stopped else { return }
        var byte: UInt8 = 1
        _ = write(stopped.wake, &byte, 1)
        stopped.done.wait()  // 接连接的线程退出，并关掉监听和唤醒的读端
        close(stopped.wake)
        // 在锁里 shutdown：连接线程先在锁里登记退出、再关 fd，所以这里碰到的 fd 都还是那条连接的。
        lock.withLock {
            for fd in connections.values { shutdown(fd, SHUT_RDWR) }
        }
        var st = stat()
        if lstat(stopped.path, &st) == 0, st.st_ino == stopped.inode { unlink(stopped.path) }
    }

    // MARK: 连接

    private func acceptLoop(listen fd: Int32, wake: Int32, done: DispatchSemaphore) {
        defer {
            close(fd)
            close(wake)
            done.signal()
        }
        var fds = [pollfd(fd: fd, events: Int16(POLLIN), revents: 0), pollfd(fd: wake, events: Int16(POLLIN), revents: 0)]
        while true {
            let n = poll(&fds, 2, -1)
            if n < 0 {
                if errno == EINTR { continue }
                return
            }
            if fds[1].revents != 0 { return }
            guard fds[0].revents & Int16(POLLIN) != 0 else { continue }
            let c = accept(fd, nil, nil)
            guard c >= 0 else { continue }
            UnixSocket.configure(c)
            var uid: uid_t = 0
            var gid: gid_t = 0
            guard getpeereid(c, &uid, &gid) == 0, uid == getuid(), let id = register(c) else {
                close(c)
                continue
            }
            let thread = Thread { [self] in serve(c, id: id) }
            thread.name = "MCP 连接"
            thread.start()
        }
    }

    private func register(_ fd: Int32) -> Int? {
        lock.withLock {
            guard listenFd >= 0, connections.count < Self.maxConnections else { return nil }
            nextConnection += 1
            connections[nextConnection] = fd
            return nextConnection
        }
    }

    private func serve(_ fd: Int32, id: Int) {
        defer {
            _ = lock.withLock { connections.removeValue(forKey: id) }
            close(fd)
        }
        let session = MCPSession(tools: tools, identity: identity)
        let reader = LineReader(fd: fd, maxLine: Self.maxLineBytes)
        while true {
            switch reader.next() {
            case .end:
                return
            case .tooLong:
                let e: JSONValue = ["jsonrpc": "2.0", "id": nil,
                                    "error": ["code": -32600, "message": .string("请求超过 \(Self.maxLineBytes >> 20) MiB，断开")]]
                _ = Self.writeLine(fd, e.bytes)
                return
            case .line(let line, let receivedAt):
                if line.allSatisfy({ $0 == 32 || $0 == 9 }) { continue }
                let reply = Self.wait { await session.handle(line) }
                guard let bytes = reply.bytes else { continue }
                guard Self.writeLine(fd, bytes) else { return }
                if let observer, let method = reply.method {
                    let ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - receivedAt
                    observer(RequestTiming(method: method, tool: reply.tool, nanoseconds: ns))
                }
            }
        }
    }

    private static func writeLine(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
        var out = bytes
        out.append(10)
        return out.withUnsafeBytes { UnixSocket.writeAll(fd, $0) }
    }

    /// 在连接线程（不是并发线程池里的线程）上等一个异步操作做完。
    private static func wait<T: Sendable>(_ operation: @escaping @Sendable () async -> T) -> T {
        let box = Rendezvous<T>()
        Task.detached { box.put(await operation()) }
        return box.take()
    }
}

/// 一次性交接一个值：一边 put，一边 take（take 等到 put 为止）。信号量保证先后。
private final class Rendezvous<T: Sendable>: @unchecked Sendable {
    private let ready = DispatchSemaphore(value: 0)
    private var value: T?

    func put(_ v: T) {
        value = v
        ready.signal()
    }

    func take() -> T {
        ready.wait()
        return value!
    }
}

/// 按行读（MCP 的 stdio 和套接字传输都是一行一条 JSON）。行尾的 \r 去掉；对端关了时剩下的半行也算一行。
final class LineReader {
    enum Next {
        /// 一行（不含换行）和读到它时的时刻（CLOCK_UPTIME_RAW，纳秒）。
        case line([UInt8], UInt64)
        case end
        case tooLong
    }

    private let fd: Int32
    private let maxLine: Int
    private var buffer: [UInt8] = []
    private var start = 0
    private var scanned = 0
    private var lastRead: UInt64 = 0
    private var eof = false
    private var chunk = [UInt8](repeating: 0, count: 1 << 16)

    init(fd: Int32, maxLine: Int) {
        self.fd = fd
        self.maxLine = maxLine
    }

    func next() -> Next {
        while true {
            if let nl = buffer[scanned...].firstIndex(of: 10) {
                return .line(take(upTo: nl, skip: 1), lastRead)
            }
            scanned = buffer.count
            if eof {
                return start < buffer.count ? .line(take(upTo: buffer.count, skip: 0), lastRead) : .end
            }
            if buffer.count - start > maxLine { return .tooLong }
            if start > 0 {
                buffer.removeSubrange(0..<start)
                scanned -= start
                start = 0
            }
            let n = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress!, $0.count) }
            if n < 0 && errno == EINTR { continue }
            if n <= 0 {
                eof = true
                continue
            }
            lastRead = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            buffer.append(contentsOf: chunk[0..<n])
        }
    }

    private func take(upTo end: Int, skip: Int) -> [UInt8] {
        var e = end
        if e > start, buffer[e - 1] == 13 { e -= 1 }
        let line = Array(buffer[start..<e])
        start = end + skip
        scanned = start
        if start >= buffer.count {
            buffer.removeAll(keepingCapacity: true)
            start = 0
            scanned = 0
        }
        return line
    }
}
