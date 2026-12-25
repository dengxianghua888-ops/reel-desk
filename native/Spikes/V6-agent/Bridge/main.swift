// V6 验证 · stdio 小桥：外接 Agent（Claude Code、Codex）按 stdio 方式启动它，
// 它连上应用进程里的 MCP 套接字，两个方向原样转发字节（两边都是一行一条 JSON），不解析。
// Agent 关掉 stdin 就半关套接字写端，等应用把剩下的回复发完再退；应用断开它也退。不常驻。
// 用法：v6bridge [--socket <路径>]；不给就读环境变量 EDITING_AGENT_SOCKET。
import Darwin

signal(SIGPIPE, SIG_IGN)

var sockPath = getenv("EDITING_AGENT_SOCKET").map { String(cString: $0) }
if let i = CommandLine.arguments.firstIndex(of: "--socket"), i + 1 < CommandLine.arguments.count {
    sockPath = CommandLine.arguments[i + 1]
}
guard let sockPath else {
    fputs("v6bridge：没给套接字路径（--socket 或 EDITING_AGENT_SOCKET）\n", stderr)
    exit(64)
}

let sock = connectUnix(sockPath)
guard sock >= 0 else {
    fputs("v6bridge：剪辑 Agent 没在运行，连不上 \(sockPath)。先打开应用再连。\n", stderr)
    exit(69)
}

/// 从 from 读、往 to 写，直到读到结尾；写失败返回 false。
func pump(_ from: Int32, _ to: Int32) -> Bool {
    var buf = [UInt8](repeating: 0, count: 1 << 16)
    while true {
        let n = buf.withUnsafeMutableBytes { read(from, $0.baseAddress!, $0.count) }
        if n < 0 && errno == EINTR { continue }
        if n <= 0 { return true }
        let ok = buf.withUnsafeBytes { writeAll(to, UnsafeRawBufferPointer(rebasing: $0[0..<n])) }
        if !ok { return false }
    }
}

// Agent → 应用：另起一条线程。stdin 结束就半关写端，应用读到结尾会关连接。
var thread: pthread_t?
pthread_create(&thread, nil, { _ in
    _ = pump(0, sock)
    shutdown(sock, SHUT_WR)
    return nil
}, nil)

// 应用 → Agent：主线程。应用关连接或 Agent 不再收，就退出。
_ = pump(sock, 1)
exit(0)
