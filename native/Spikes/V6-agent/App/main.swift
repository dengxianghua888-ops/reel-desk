// V6 验证 · 最小「应用」进程：内存里一份工程、命令登记表、日志库，MCP 挂在本进程的 Unix 套接字上。
// 用法：v6app --socket <路径> --db <路径> [--fullfsync]
// 没有本机 HTTP，没有第二个常驻进程；外接 Agent 经 v6bridge（按需启动的 stdio 小桥）进来。
import Darwin
import Foundation

func arg(_ name: String) -> String? {
    let a = CommandLine.arguments
    guard let i = a.firstIndex(of: name), i + 1 < a.count else { return nil }
    return a[i + 1]
}

guard let sockPath = arg("--socket"), let dbPath = arg("--db") else {
    fputs("用法：v6app --socket <路径> --db <路径> [--fullfsync]\n", stderr)
    exit(64)
}

signal(SIGPIPE, SIG_IGN)

// 单实例：套接字能连上说明已有一个在跑；连不上就是上次留下的，删掉。
let probeFd = connectUnix(sockPath)
if probeFd >= 0 {
    close(probeFd)
    fputs("已有一个应用在 \(sockPath) 上运行\n", stderr)
    exit(75)
}
unlink(sockPath)

let journal: Journal
do { journal = try Journal(path: dbPath, fullfsync: CommandLine.arguments.contains("--fullfsync")) } catch {
    fputs("\(error)\n", stderr)
    exit(70)
}
let server = MCPServer(journal: journal)

let listenFd = socket(AF_UNIX, SOCK_STREAM, 0)
guard listenFd >= 0, withSockaddr(sockPath, { bind(listenFd, $0, $1) }) == 0 else {
    fputs("绑定套接字失败：\(sockPath)（\(String(cString: strerror(errno)))）\n", stderr)
    exit(71)
}
chmod(sockPath, 0o600)  // 只有本用户能连
guard listen(listenFd, 16) == 0 else { fputs("listen 失败\n", stderr); exit(71) }

// 退出时删掉套接字文件。
let sockPathC = strdup(sockPath)
for sig in [SIGTERM, SIGINT] {
    signal(sig) { _ in unlink(sockPathC); _exit(0) }
}

print("ready \(sockPath)")
fflush(stdout)

func serve(_ fd: Int32) {
    let session = Session()
    let reader = LineReader(fd)
    while let (line, receivedAt) = reader.next() {
        if line.isEmpty { continue }
        let (reply, timing) = server.handle(line, session)
        guard let reply else { continue }
        if !writeLine(fd, reply) { break }
        if let timing { server.record(total: nowNs() - receivedAt, timing) }
    }
    close(fd)
    fputs("连接断开：\(session.actor)，协议 \(session.protocolVersion)，收到 \(session.seen.joined(separator: " → "))\n", stderr)
}

while true {
    let fd = accept(listenFd, nil, nil)
    if fd < 0 { if errno == EINTR { continue }; break }
    var on: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    Thread.detachNewThread { serve(fd) }
}
