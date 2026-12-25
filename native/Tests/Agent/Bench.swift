// 计时（不在快测里跑）：测试程序带 --bench 进来，由 bench.sh 在 perf 锁里用优化版跑。
//
//   --bench probe <目录>                         静盘探针：200 次 4 KB 追加写 + fsync，打印中位和 p95（毫秒）
//   --bench run <目录> <小桥可执行文件> <条数>     起服务（内核 Engine，正式落盘设置 WAL + synchronous=FULL），
//                                                先直连、再经小桥，各发「条数」条改工程的命令
//   --bench serve <目录>                          只起服务（内核 Engine），打印 ready，等 stdin 读到结尾再停：
//                                                给外接 Agent（Codex）单次连接试用
//
// 负载：一条连接上串行交替「放一个片段」「删掉它」，等到回复再发下一条；草稿的文档大小不变，步数从 0 长到上限
// （`StoreOptions.draftMaxSteps`，500）就丢掉这一份，丢这一下不计时；新的一份由下一条命令顺带开，那条照样计时。
// 先预热 200 条不计。口径：
// - 应用内：服务读到请求字节起，到回复写完（`MCPServer` 的 observer）。
// - 往返：客户端写请求前，到读到回复。经小桥时客户端是小桥的 stdin/stdout，和外接 Agent 看到的一样。
import Agent
import Foundation
import Kernel

enum AgentBench {
    static func main(_ args: [String]) async -> Int32 {
        do {
            switch args.first {
            case "probe" where args.count == 2:
                let (median, p95) = try diskProbe(dir: args[1])
                print(String(format: "DISK %.3f %.3f", median, p95))
                return 0
            case "run" where args.count == 4:
                try await run(dir: args[1], bridge: args[2], n: Int(args[3]) ?? 2000)
                return 0
            case "serve" where args.count == 2:
                let endpoint = try Engine.open(args[1] + "/serve.sqlite")
                try await registerTestAsset(endpoint)
                let server = MCPServer(tools: AgentTools(endpoint: endpoint))
                try server.start(socketPath: args[1] + "/s")
                print("ready \(args[1])/s")
                fflush(stdout)
                try await offPool { while readLine() != nil {} }
                server.stop()
                return 0
            default:
                print("用法：--bench probe <目录> | --bench run <目录> <小桥> <条数> | --bench serve <目录>")
                return 64
            }
        } catch {
            print("计时失败：\(error)")
            return 1
        }
    }

    // MARK: 静盘探针

    static func diskProbe(dir: String) throws -> (Double, Double) {
        let path = dir + "/probe.bin"
        let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_APPEND, 0o600)
        guard fd >= 0 else { throw TestError("打不开 \(path)") }
        defer { close(fd); unlink(path) }
        let block = [UInt8](repeating: 0x5A, count: 4096)
        var ms: [Double] = []
        for _ in 0..<200 {
            let t0 = DispatchTime.now().uptimeNanoseconds
            _ = block.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            fsync(fd)
            ms.append(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6)
        }
        ms.sort()
        return (ms[ms.count / 2], ms[ms.count * 95 / 100])
    }

    // MARK: 计时

    final class Samples: @unchecked Sendable {
        private let lock = NSLock()
        private var ns: [UInt64] = []
        func add(_ t: RequestTiming) {
            guard t.tool == "insert_clip" || t.tool == "delete_clip" else { return }
            lock.withLock { ns.append(t.nanoseconds) }
        }
        func take() -> [UInt64] { lock.withLock { defer { ns.removeAll() }; return ns } }
    }

    static func run(dir: String, bridge: String, n: Int) async throws {
        let endpoint = try Engine.open(dir + "/bench.sqlite")
        try await registerTestAsset(endpoint)  // 负载放的片段引用 a1
        let samples = Samples()
        let server = MCPServer(tools: AgentTools(endpoint: endpoint), observer: { samples.add($0) })
        let socket = dir + "/s"
        try server.start(socketPath: socket)
        defer { server.stop() }
        print("工程库 \(dir)/bench.sqlite（WAL、synchronous=FULL），每段先预热 200 条，再计 \(n) 条")

        let direct = try LineChannel.connect(socket)
        var counter = 0
        _ = try load(direct, 200, &counter)
        _ = samples.take()
        let directTrip = try load(direct, n, &counter)
        report("应用内（直连那段）", samples.take())
        report("往返·直连套接字", directTrip)
        direct.close()

        let child = try BridgeChild(socket: socket, executable: bridge)
        _ = try load(child.channel, 200, &counter)
        _ = samples.take()
        let bridged = try load(child.channel, n, &counter)
        report("应用内（经小桥那段）", samples.take())
        report("往返·经小桥", bridged)
        try child.closeStdin()
        _ = try child.waitExitSync()

        var starts: [UInt64] = []
        for _ in 0..<20 {
            let t0 = DispatchTime.now().uptimeNanoseconds
            let b = try BridgeChild(socket: socket, executable: bridge)
            _ = try result(try b.channel.callSync(modern(1, "server/discover", client: "bench")))
            starts.append(DispatchTime.now().uptimeNanoseconds - t0)
            try b.closeStdin()
            _ = try b.waitExitSync()
        }
        report("小桥启动到第一条回复", starts)
        let drafts = try rawInt(dir + "/bench.sqlite", "SELECT count(*) FROM draft")
        print("共开了 \(drafts) 份草稿，每份最多 \(StoreOptions.draftMaxSteps) 步（命令进草稿，不进日志）")
    }

    /// 串行发 `count` 条改工程的命令，返回每条的往返纳秒。
    static func load(_ channel: LineChannel, _ count: Int, _ counter: inout Int) throws -> [UInt64] {
        var out: [UInt64] = []
        out.reserveCapacity(count)
        for _ in 0..<count {
            counter += 1
            let id = "b\((counter + 1) / 2)"
            let message = counter % 2 == 1
                ? call(Int64(counter), "insert_clip", insertArgs(id), client: "bench")
                : call(Int64(counter), "delete_clip", ["clip": .string(id), "ripple": false], client: "bench")
            let t0 = DispatchTime.now().uptimeNanoseconds
            let reply = try channel.callSync(message)
            out.append(DispatchTime.now().uptimeNanoseconds - t0)
            let steps = try structured(reply)["steps"]?.intValue ?? 0
            if counter % 2 == 0, steps + 2 > Int64(StoreOptions.draftMaxSteps) {  // 放不下下一对了
                _ = try structured(try channel.callSync(call(-Int64(counter), "discard_draft", client: "bench")))
            }
        }
        return out
    }

    static func report(_ label: String, _ ns: [UInt64]) {
        let ms = ns.sorted().map { Double($0) / 1e6 }
        guard !ms.isEmpty else { return print("\(label)：没有样本") }
        func p(_ q: Int) -> Double { ms[min(ms.count - 1, ms.count * q / 100)] }
        print(String(format: "%@：%d 条，p50 %.3f 毫秒，p95 %.3f，p99 %.3f，最大 %.3f", label, ms.count, p(50), p(95), p(99),
                     ms.last!))
    }
}
