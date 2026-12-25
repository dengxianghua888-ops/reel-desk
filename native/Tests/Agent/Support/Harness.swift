// 测试脚手架：临时目录、一套起好的服务（真工程 Engine + 工具 + 套接字）、按行收发的客户端、请求构造、起小桥子进程。
// 等对端回复或关闭；挂死由快测脚本的看门狗处理。
import Agent
import Foundation
import Kernel
import SQLite3

struct TestError: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
}

let second = TimeBase.perSecond

/// TMPDIR 下的新目录（test.sh 把 TMPDIR 指到外盘上这次运行的目录）。名字短：套接字路径不能超过 103 字节。
func scratchDirectory() throws -> String {
    guard let base = ProcessInfo.processInfo.environment["TMPDIR"], !base.isEmpty else {
        throw TestError("没有 TMPDIR；请用 native/scripts/test.sh 跑")
    }
    var template = Array(((base.hasSuffix("/") ? base : base + "/") + "ag.XXXXXX").utf8CString)
    guard mkdtemp(&template) != nil else { throw TestError("mkdtemp 失败：\(errno)") }
    let dir = String(decoding: template.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    guard (dir + "/s").utf8.count <= UnixSocket.maxPathBytes else {
        throw TestError("TMPDIR 太长，套接字路径超过 \(UnixSocket.maxPathBytes) 字节：\(dir)/s")
    }
    return dir
}

/// 绕过服务直接查工程库里的一个整数（另开一个 SQLite 连接，看到的就是已提交的）。
func rawInt(_ path: String, _ sql: String) throws -> Int64 {
    var db: OpaquePointer?
    guard sqlite3_open(path, &db) == SQLITE_OK else { throw TestError("打不开 \(path)") }
    defer { sqlite3_close(db) }
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw TestError(String(cString: sqlite3_errmsg(db))) }
    defer { sqlite3_finalize(stmt) }
    guard sqlite3_step(stmt) == SQLITE_ROW else { throw TestError("没有结果：\(sql)") }
    return sqlite3_column_int64(stmt, 0)
}

/// 测试里片段引用的素材 a1（`insertArgs` 用它）。内核要求先登记素材才能放片段，所以 Rig 起好就以用户身份
/// 登记它：工程日志的第 1 步就是这条 import_asset。时长一小时，放得下测试里的任何片段。
func registerTestAsset(_ engine: Engine) async throws {
    let media = MediaInfo(duration: 3600 * second, width: 1920, height: 1080, frameDuration: second / 25,
                          variableFrameRate: false, codec: "avc1", bitDepth: 8, transfer: "BT.709", primaries: "BT.709",
                          matrix: "BT.709", rotation: 0, hasAudio: true)
    _ = try await engine.perform(ImportAsset(asset: Asset(id: "a1", path: "/片/a1.mov", bookmark: Data(), size: 1, modified: 0,
                                                          fingerprint: "0000000000000000", media: media)), actor: "user")
}

/// 一套起好的服务：临时目录里的真工程（Engine，已登记素材 a1）+ 工具 + 挂在临时目录套接字上的 MCP 服务。
/// 要自己登记 a1 的测试传 `asset: false`。
final class Rig: @unchecked Sendable {
    let dir: String
    let socket: String
    let endpoint: Engine
    let media = MediaHooks()
    let tools: AgentTools
    let server: MCPServer

    init(start: Bool = true, asset: Bool = true, options: StoreOptions = .init()) async throws {
        dir = try scratchDirectory()
        socket = dir + "/s"
        endpoint = try Engine.open(dir + "/p.sqlite", options: options)
        tools = AgentTools(endpoint: endpoint, media: media)
        server = MCPServer(tools: tools)
        if asset { try await registerTestAsset(endpoint) }
        if start { try server.start(socketPath: socket) }
    }

    deinit { server.stop() }

    var dbPath: String { endpoint.path }

    func connect() throws -> LineChannel { try LineChannel.connect(socket) }

    func journalCount() throws -> Int64 { try rawInt(dbPath, "SELECT count(*) FROM journal") }
}

/// 在单独的线程上跑会阻塞的代码。测试的线程在 Swift 并发线程池里，服务那头执行命令也要用这个池；
/// 测试并行跑时要是都在池里阻塞着等回复，服务就没有线程可用，会一起卡到超时。
func offPool<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { (c: CheckedContinuation<T, any Error>) in
        Thread { c.resume(with: Result { try body() }) }.start()
    }
}

/// 一行一条 JSON 的收发。可以是套接字（读写同一个 fd），也可以是子进程的两根管子。
/// 带 Sync 的会阻塞当前线程（计时用）；不带的在别的线程上等（测试用）。同一时间只在一处用。
final class LineChannel: @unchecked Sendable {
    let readFd: Int32
    let writeFd: Int32
    private var buffer: [UInt8] = []

    init(read: Int32, write: Int32) {
        readFd = read
        writeFd = write
    }

    static func connect(_ path: String) throws -> LineChannel {
        let fd = UnixSocket.connect(path)
        guard fd >= 0 else { throw TestError("连不上 \(path)：\(String(cString: strerror(errno)))") }
        return LineChannel(read: fd, write: fd)
    }

    func send(_ message: JSONValue) throws { try sendRaw(message.bytes) }

    func sendRaw(_ bytes: [UInt8]) throws {
        var b = bytes
        b.append(10)
        guard b.withUnsafeBytes({ UnixSocket.writeAll(writeFd, $0) }) else { throw TestError("写不出去") }
    }

    func receive() async throws -> JSONValue { try await offPool { try self.receiveSync() } }

    func call(_ message: JSONValue) async throws -> JSONValue {
        try send(message)
        return try await receive()
    }

    func receiveLine() async throws -> [UInt8]? { try await offPool { try self.receiveLineSync() } }

    func receiveSync() throws -> JSONValue {
        guard let line = try receiveLineSync() else { throw TestError("对端关了，没等到回复") }
        return try JSONValue.parse(line)
    }

    func callSync(_ message: JSONValue) throws -> JSONValue {
        try send(message)
        return try receiveSync()
    }

    /// 下一行；对端关了返回 nil。
    func receiveLineSync() throws -> [UInt8]? {
        while true {
            if let nl = buffer.firstIndex(of: 10) {
                let line = Array(buffer[..<nl])
                buffer.removeSubrange(...nl)
                return line
            }
            var chunk = [UInt8](repeating: 0, count: 1 << 16)
            let r = chunk.withUnsafeMutableBytes { read(readFd, $0.baseAddress!, $0.count) }
            if r < 0 && errno == EINTR { continue }
            if r < 0 { throw TestError("读取回复失败：\(errno)") }
            if r == 0 { return nil }
            buffer.append(contentsOf: chunk[0..<r])
        }
    }

    func close() {
        Darwin.close(readFd)
        if writeFd != readFd { Darwin.close(writeFd) }
    }
}

// MARK: - 请求

let modernVersion = MCPProtocol.modernVersions[0]

/// 现行版请求：_meta 带协议版本和客户端身份。
func modern(_ id: Int64, _ method: String, _ params: [String: JSONValue] = [:],
            client: String = "probe", version: String = modernVersion) -> JSONValue {
    var p = params
    p["_meta"] = [MCPProtocol.versionKey: .string(version),
                  MCPProtocol.clientInfoKey: ["name": .string(client), "version": "1.0"]]
    return ["jsonrpc": "2.0", "id": .int(id), "method": .string(method), "params": .object(p)]
}

/// 旧版请求：不带 _meta。
func legacy(_ id: Int64?, _ method: String, _ params: [String: JSONValue] = [:]) -> JSONValue {
    var m: JSONValue = ["jsonrpc": "2.0", "method": .string(method), "params": .object(params)]
    if let id, case .object(var o) = m {
        o["id"] = .int(id)
        m = .object(o)
    }
    return m
}

func call(_ id: Int64, _ tool: String, _ args: [String: JSONValue] = [:], client: String = "probe") -> JSONValue {
    modern(id, "tools/call", ["name": .string(tool), "arguments": .object(args)], client: client)
}

func insertArgs(_ id: String, track: String = "v1", start: Ticks = 0, length: Ticks = second) -> [String: JSONValue] {
    ["track": .string(track), "clip": ["id": .string(id), "asset": "a1", "in": 0, "out": .int(length), "start": .int(start)]]
}

/// 回复里的 result；是错误回复就抛错。
func result(_ reply: JSONValue) throws -> [String: JSONValue] {
    guard let r = reply["result"]?.objectValue else { throw TestError("不是成功回复：\(reply.text)") }
    return r
}

/// 工具调用回复里的 structuredContent（要求 isError 为假）。
func structured(_ reply: JSONValue) throws -> JSONValue {
    let r = try result(reply)
    guard r["isError"] == false, let s = r["structuredContent"] else { throw TestError("工具报错：\(reply.text)") }
    return s
}

/// 工具调用回复里的错误说明（要求 isError 为真）。
func toolError(_ reply: JSONValue) throws -> String {
    let r = try result(reply)
    guard r["isError"] == true, let text = r["content"]?.arrayValue?.first?["text"]?.stringValue else {
        throw TestError("应该报错：\(reply.text)")
    }
    return text
}

// MARK: - 小桥子进程

/// 起一个小桥子进程。默认是本测试程序带 `--bridge`（跑的就是小桥的 `Bridge.main`）；计时时给编好的小桥。
final class BridgeChild: @unchecked Sendable {
    let process = Process()
    let channel: LineChannel
    private let stdin = Pipe()
    private let stdout = Pipe()
    private let stderr = Pipe()
    private let exited = DispatchSemaphore(value: 0)

    init(socket: String?, environment extra: [String: String] = [:], executable: String? = nil) throws {
        if let executable {
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = socket.map { ["--socket", $0] } ?? []
        } else {
            guard let exe = Bundle.main.executableURL else { throw TestError("找不到测试程序自己") }
            process.executableURL = exe
            process.arguments = ["--bridge"] + (socket.map { ["--socket", $0] } ?? [])
        }
        var env = ProcessInfo.processInfo.environment
        env[AgentSocket.environmentKey] = nil
        env.merge(extra) { _, new in new }
        process.environment = env
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        let done = exited
        process.terminationHandler = { _ in done.signal() }
        try process.run()
        channel = LineChannel(read: stdout.fileHandleForReading.fileDescriptor,
                              write: stdin.fileHandleForWriting.fileDescriptor)
    }

    /// Agent 断开：关掉小桥的 stdin。
    func closeStdin() throws { try stdin.fileHandleForWriting.close() }

    func waitExit() async throws -> Int32 { try await offPool { try self.waitExitSync() } }

    /// 等子进程退出，返回退出码。
    func waitExitSync() throws -> Int32 {
        guard exited.wait(timeout: .now() + 10) == .success else {
            process.terminate()
            throw TestError("小桥 10 秒没退出")
        }
        return process.terminationStatus
    }

    var errorText: String {
        String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }
}
