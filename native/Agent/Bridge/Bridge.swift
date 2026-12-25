// stdio 小桥：外接 Agent（Claude Code、Codex）按 stdio 方式启动它，它连上应用进程里的 MCP 套接字，
// 两个方向原样转发字节（两边都是一行一条 JSON），不解析。不常驻：
// - Agent 关掉 stdin：半关套接字写端，等应用把剩下的回复发完、关连接，小桥退出（0）。
// - 应用先关连接（应用退出了）：往 stderr 说一句，退出（69）。
// - 连不上应用：往 stderr 说清楚，退出（69）；路径不对退出（64）。
//
// 编成单独的可执行文件（只依赖 Darwin，不加载 Foundation）：
//   SWIFT_USE_OLD_DRIVER=1 swiftc -O -parse-as-library -D EDITING_AGENT_BRIDGE_MAIN \
//     -module-name EditingAgentBridge -module-cache-path <外盘目录> \
//     native/Agent/Bridge/*.swift -o editing-agent-bridge
// 这一目录同时编进 Agent 模块（没有 EDITING_AGENT_BRIDGE_MAIN，就没有 @main），测试直接调 `Bridge.main`。
//
// 用法：editing-agent-bridge [--socket <路径>]；不给就读环境变量 EDITING_AGENT_SOCKET，
// 再没有就用 `AgentSocket.defaultRelativePath`（相对主目录）。
import Darwin

#if EDITING_AGENT_BRIDGE_MAIN
@main struct BridgeMain {
    static func main() {
        exit(Bridge.main(arguments: CommandLine.arguments))
    }
}
#endif

public enum Bridge {
    public static let exitUsage: Int32 = 64
    public static let exitUnavailable: Int32 = 69

    /// 跑到连接结束，返回退出码。`arguments` 含程序名。
    public static func main(arguments: [String]) -> Int32 {
        signal(SIGPIPE, SIG_IGN)
        var path: String?
        if let i = arguments.firstIndex(of: "--socket") {
            guard i + 1 < arguments.count else { return fail(exitUsage, "--socket 后面要跟套接字路径") }
            path = arguments[i + 1]
        }
        path = path ?? AgentSocket.resolve(environment: env(AgentSocket.environmentKey), home: env("HOME"))
        guard let path else { return fail(exitUsage, "不知道套接字在哪：没有 --socket、\(AgentSocket.environmentKey)，也没有 HOME") }
        guard UnixSocket.address(path) != nil else {
            return fail(exitUsage, "套接字路径为空或超过 \(UnixSocket.maxPathBytes) 字节：\(path)")
        }

        let sock = UnixSocket.connect(path)
        guard sock >= 0 else {
            let reason = String(cString: strerror(errno))
            return fail(exitUnavailable, "剪辑 Agent 没在运行，连不上 \(path)（\(reason)）。先打开剪辑 Agent 再连。")
        }

        // Agent → 应用：另起一条线程。stdin 读到结尾就半关写端，应用处理完剩下的请求会关连接。
        let ctx = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
        ctx.pointee = sock
        var thread: pthread_t?
        let rc = pthread_create(&thread, nil, { raw in
            let s = raw.assumingMemoryBound(to: Int32.self).pointee
            _ = Bridge.pump(from: 0, to: s)
            stdinClosed.store()
            shutdown(s, SHUT_WR)
            return nil
        }, ctx)
        guard rc == 0 else { return fail(exitUnavailable, "起转发线程失败（\(rc)）") }

        // 应用 → Agent：本线程。应用关连接、或 Agent 不再收（stdout 写失败），就退出。
        let wroteAll = pump(from: sock, to: 1)
        if wroteAll && !stdinClosed.load() {
            return fail(exitUnavailable, "剪辑 Agent 关闭了连接（应用退出了？）。")
        }
        return 0
    }

    /// 从 `from` 读、往 `to` 写，直到读到结尾（返回 true）或写失败（返回 false）。
    static func pump(from: Int32, to: Int32) -> Bool {
        let size = 1 << 16
        let buf = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
        defer { buf.deallocate() }
        while true {
            let n = read(from, buf, size)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return true }
            if !UnixSocket.writeAll(to, UnsafeRawBufferPointer(start: buf, count: n)) { return false }
        }
    }

    private static func env(_ key: String) -> String? {
        getenv(key).map { String(cString: $0) }
    }

    private static func fail(_ code: Int32, _ message: String) -> Int32 {
        let line = "editing-agent-bridge：\(message)\n"
        _ = line.withCString { fputs($0, stderr) }
        return code
    }
}

/// stdin 是否已读到结尾。两条线程之间只传这一位。
private let stdinClosed = LockedFlag()

/// 带 pthread 互斥锁的一位标记（小桥不加载 Foundation，不用 NSLock）。
final class LockedFlag: @unchecked Sendable {
    private let m: UnsafeMutablePointer<pthread_mutex_t> = {
        let m = UnsafeMutablePointer<pthread_mutex_t>.allocate(capacity: 1)
        pthread_mutex_init(m, nil)
        return m
    }()
    private var value = false
    func store() { pthread_mutex_lock(m); value = true; pthread_mutex_unlock(m) }
    func load() -> Bool { pthread_mutex_lock(m); defer { pthread_mutex_unlock(m) }; return value }
}
