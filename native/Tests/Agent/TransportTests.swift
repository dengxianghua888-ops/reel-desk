// 传输：套接字的启停和单实例；一次连接内串行、多条连接同时在线；小桥转发、Agent 断开就退、
// 应用退出就退、找不到应用报清楚的错。小桥用本测试程序带 --bridge 起子进程，跑的是同一份 `Bridge.main`。
import Agent
import Foundation
import Kernel
import Testing

@Suite struct TransportTests {
    @Test func socketLifecycleAndSingleInstance() async throws {
        let rig = try await Rig()
        var st = stat()
        #expect(lstat(rig.socket, &st) == 0)
        #expect(st.st_mode & S_IFMT == S_IFSOCK && st.st_mode & 0o777 == 0o600)

        let other = MCPServer(tools: rig.tools)
        #expect(throws: MCPServerError.alreadyRunning(rig.socket)) { try other.start(socketPath: rig.socket) }
        #expect(throws: MCPServerError.alreadyStarted) { try rig.server.start(socketPath: rig.socket) }

        rig.server.stop()
        #expect(lstat(rig.socket, &st) != 0)  // 停了就删掉套接字文件
        try rig.server.start(socketPath: rig.socket)  // 停了还能再起
        rig.server.stop()

        // 上次崩溃留下的套接字文件：连不上，删掉重建。
        let stale = socket(AF_UNIX, SOCK_STREAM, 0)
        let bound = UnixSocket.withAddress(try #require(UnixSocket.address(rig.socket))) { bind(stale, $0, $1) }
        close(stale)
        #expect(bound == 0 && lstat(rig.socket, &st) == 0)
        try rig.server.start(socketPath: rig.socket)
        let client = try rig.connect()
        _ = try result(try await client.call(modern(1, "server/discover")))
        client.close()
        rig.server.stop()

        // 路径上是别的文件：不动它，报错。
        let file = rig.dir + "/f"
        #expect(FileManager.default.createFile(atPath: file, contents: Data("留着".utf8)))
        #expect(throws: MCPServerError.occupied(file)) { try rig.server.start(socketPath: file) }
        #expect(FileManager.default.contents(atPath: file) == Data("留着".utf8))

        // 上一级目录没有就建成只有本用户能进的。
        let nested = rig.dir + "/d/s"
        try rig.server.start(socketPath: nested)
        #expect(stat(rig.dir + "/d", &st) == 0 && st.st_mode & 0o777 == 0o700)
        rig.server.stop()

        let long = rig.dir + "/" + String(repeating: "长", count: 40)
        #expect(throws: MCPServerError.pathTooLong(long)) { try rig.server.start(socketPath: long) }
    }

    @Test func oneConnectionIsServedInOrder() async throws {
        let rig = try await Rig()
        let client = try rig.connect()
        defer { client.close() }
        // 一口气发 20 条（一次写出去，回复都很短，不会两头写满缓冲互相等），回复按发的顺序回来，
        // 草稿的步数递增。
        var batch: [UInt8] = []
        for i in 1...20 {
            let m = i % 4 == 0 ? modern(Int64(i), "ping") : call(Int64(i), "insert_clip", insertArgs("c\(i)", start: Int64(i) * second))
            batch += m.bytes + [10]
        }
        #expect(batch.withUnsafeBytes { UnixSocket.writeAll(client.writeFd, $0) })
        var seqs: [Int64] = []
        for i in 1...20 {
            let reply = try await client.receive()
            #expect(reply["id"] == .int(Int64(i)))
            if i % 4 != 0, let steps = try structured(reply)["steps"]?.intValue { seqs.append(steps) }
        }
        #expect(seqs == Array(1...15))
    }

    @Test func manyConnectionsAtOnce() async throws {
        let rig = try await Rig()
        let clients = 4, each = 25
        let failures = FailureLog()
        _ = try await offPool {
            DispatchQueue.concurrentPerform(iterations: clients) { k in
                do {
                    let client = try rig.connect()
                    defer { client.close() }
                    for i in 0..<each {
                        let args = insertArgs("k\(k)c\(i)", track: "v\(k)", start: Int64(i) * second)
                        _ = try structured(try client.callSync(call(Int64(i), "insert_clip", args, client: "c\(k)")))
                    }
                } catch {
                    failures.add("\(error)")
                }
            }
        }
        #expect(failures.items.isEmpty, "\(failures.items)")
        // 每个客户端是一个执行者，各有一份草稿；工程不动。
        let drafts = await rig.endpoint.liveDrafts()
        #expect(drafts.map(\.steps.count) == Array(repeating: each, count: clients))
        #expect(drafts.allSatisfy { $0.document?.clipCount == each })
        #expect(await rig.endpoint.lastSeq == 1)
        #expect(rig.server.connectionCount <= clients)
    }

    @Test func stopClosesOpenConnections() async throws {
        let rig = try await Rig()
        let client = try rig.connect()
        defer { client.close() }
        _ = try result(try await client.call(modern(1, "server/discover")))
        rig.server.stop()
        #expect(try await client.receiveLine() == nil)
    }

    @Test func bridgeForwardsAndExitsWhenAgentLeaves() async throws {
        let rig = try await Rig()
        let bridge = try BridgeChild(socket: rig.socket)
        // 连发三条再一起收：现行版发现、清单、改工程。
        try bridge.channel.send(modern(1, "server/discover", client: "codex"))
        try bridge.channel.send(modern(2, "tools/list", client: "codex"))
        try bridge.channel.send(call(3, "insert_clip", insertArgs("c1"), client: "codex"))
        #expect(try result(try await bridge.channel.receive())["supportedVersions"] != nil)
        #expect(try result(try await bridge.channel.receive())["tools"]?.arrayValue?.isEmpty == false)
        #expect(try structured(try await bridge.channel.receive())["steps"] == 1)
        // 旧版握手也原样过。
        let i = try await bridge.channel.call(legacy(4, "initialize", ["protocolVersion": "2025-11-25"]))
        #expect(try result(i)["protocolVersion"] == "2025-11-25")

        try bridge.closeStdin()
        #expect(try await bridge.waitExit() == 0)
        #expect(try await bridge.channel.receiveLine() == nil)
        #expect(try rawInt(rig.dbPath, "SELECT count(*) FROM draft WHERE actor = 'agent:codex 1.0'") == 1)
    }

    @Test func bridgeExitsWhenAppQuits() async throws {
        let rig = try await Rig()
        let bridge = try BridgeChild(socket: nil, environment: [AgentSocket.environmentKey: rig.socket])
        _ = try result(try await bridge.channel.call(modern(1, "server/discover")))  // 路径取自环境变量
        rig.server.stop()
        #expect(try await bridge.waitExit() == Bridge.exitUnavailable)
        #expect(bridge.errorText.contains("关闭了连接"))
    }

    @Test func bridgeSaysAppIsNotRunning() async throws {
        let dir = try scratchDirectory()
        let bridge = try BridgeChild(socket: dir + "/s")
        #expect(try await bridge.waitExit() == Bridge.exitUnavailable)
        let text = bridge.errorText
        #expect(text.contains("没在运行") && text.contains(dir + "/s"))

        let tooLong = try BridgeChild(socket: dir + "/" + String(repeating: "长", count: 40))
        #expect(try await tooLong.waitExit() == Bridge.exitUsage)
    }

    @Test func defaultSocketPathFitsAndEnvWins() {
        let home = "/Users/" + String(repeating: "u", count: 20)
        let path = AgentSocket.defaultPath(home: home)
        #expect(path == home + "/" + AgentSocket.defaultRelativePath)
        #expect(UnixSocket.address(path) != nil)
        #expect(AgentSocket.resolve(environment: "/x/s", home: home) == "/x/s")
        #expect(AgentSocket.resolve(environment: "", home: home) == path)
        #expect(AgentSocket.resolve(environment: nil, home: nil) == nil)
    }
}

final class FailureLog: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [String] = []
    func add(_ s: String) { lock.withLock { list.append(s) } }
    var items: [String] { lock.withLock { list } }
}
