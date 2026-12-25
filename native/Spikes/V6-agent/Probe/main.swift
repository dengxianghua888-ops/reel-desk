// V6 验证 · 探针：自测、计时、核对。直连应用套接字，或像外接 Agent 那样拉起小桥走 stdio。
// v6probe selftest --bridge <小桥> --socket <套接字> --sample <样片>
// v6probe bench    --bridge <小桥> --socket <套接字> --sample <样片> [--n 2000] [--starts 30]
// v6probe check    --socket <套接字> --sample <样片>
// v6probe disk     --dir <目录> [--n 200]       静盘探针：4 KB 追加写 + fsync，打印中位和 p95（毫秒）
import Darwin
import Foundation

func arg(_ name: String) -> String? {
    let a = CommandLine.arguments
    guard let i = a.firstIndex(of: name), i + 1 < a.count else { return nil }
    return a[i + 1]
}
func need(_ name: String) -> String {
    guard let v = arg(name) else { fputs("缺少 \(name)\n", stderr); exit(64) }
    return v
}

@inline(__always) func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

/// 拉起一个子进程，stdin/stdout 接管道，stderr 照旧；其余描述符一律不继承。
func spawn(_ path: String, _ args: [String]) -> (pid: pid_t, stdin: Int32, stdout: Int32)? {
    var inP: [Int32] = [0, 0], outP: [Int32] = [0, 0]
    guard pipe(&inP) == 0, pipe(&outP) == 0 else { return nil }
    var fa: posix_spawn_file_actions_t?
    var attr: posix_spawnattr_t?
    posix_spawn_file_actions_init(&fa)
    posix_spawnattr_init(&attr)
    defer { posix_spawn_file_actions_destroy(&fa); posix_spawnattr_destroy(&attr) }
    posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))
    posix_spawn_file_actions_adddup2(&fa, inP[0], 0)
    posix_spawn_file_actions_adddup2(&fa, outP[1], 1)
    posix_spawn_file_actions_addinherit_np(&fa, 2)
    let argv: [UnsafeMutablePointer<CChar>?] = ([path] + args).map { strdup($0) } + [nil]
    defer { argv.forEach { free($0) } }
    var pid: pid_t = 0
    let rc = posix_spawn(&pid, path, &fa, &attr, argv, environ)
    close(inP[0]); close(outP[1])
    guard rc == 0 else { close(inP[1]); close(outP[0]); return nil }
    return (pid, inP[1], outP[0])
}

final class Client {
    let wfd: Int32, reader: LineReader, pid: pid_t
    private var nextId = 1
    /// 现行版（2026-07-28）客户端：每个请求的 _meta 带版本和身份，不握手。nil 表示旧版（先 initialize）。
    var modern: (name: String, version: String)?

    init(w: Int32, r: Int32, pid: pid_t = 0) { wfd = w; reader = LineReader(r); self.pid = pid }

    static func direct(_ sock: String) -> Client {
        let fd = connectUnix(sock)
        guard fd >= 0 else { fputs("连不上 \(sock)\n", stderr); exit(69) }
        return Client(w: fd, r: fd)
    }
    static func bridge(_ bridge: String, _ sock: String) -> Client {
        guard let p = spawn(bridge, ["--socket", sock]) else { fputs("拉不起小桥\n", stderr); exit(69) }
        return Client(w: p.stdin, r: p.stdout, pid: p.pid)
    }

    func sendRaw(_ s: String) { writeLine(wfd, Array(s.utf8)) }

    /// 发一个请求，等到同 id 的回复；返回整条回复和往返纳秒。
    func request(_ method: String, _ params: JSON = [:]) -> (JSON, UInt64) {
        let id = nextId; nextId += 1
        var p = params.object ?? [:]
        if let m = modern, p["_meta"] == nil {
            p["_meta"] = ["io.modelcontextprotocol/protocolVersion": .string(m.version),
                          "io.modelcontextprotocol/clientInfo": ["name": .string(m.name), "version": "0.1"],
                          "io.modelcontextprotocol/clientCapabilities": [:]]
        }
        let t0 = now()
        writeLine(wfd, JSON.object(["jsonrpc": "2.0", "id": .number(Double(id)), "method": .string(method), "params": .object(p)]).bytes())
        while let (line, _) = reader.next() {
            let msg = (try? JSON.parse(line)) ?? .null
            if msg["id"]?.number == Double(id) { return (msg, now() - t0) }
        }
        fputs("对端在 \(method) 的回复前断开了\n", stderr)
        exit(70)
    }
    func notify(_ method: String) {
        writeLine(wfd, JSON.object(["jsonrpc": "2.0", "method": .string(method)]).bytes())
    }
    func initialize(_ name: String, version: String = "2025-11-25") -> JSON {
        let (r, _) = request("initialize", ["protocolVersion": .string(version), "capabilities": [:],
                                            "clientInfo": ["name": .string(name), "version": "0.1"]])
        notify("notifications/initialized")
        return r
    }
    /// 调一个工具；返回 result（含 isError、structuredContent）和往返纳秒。
    func call(_ tool: String, _ args: JSON = [:]) -> (JSON, UInt64) {
        let (r, ns) = request("tools/call", ["name": .string(tool), "arguments": args])
        return (r["result"] ?? r, ns)
    }
    /// 关掉写端；是小桥就等它退出，返回退出码。
    @discardableResult
    func finish() -> Int32 {
        if pid == 0 { close(wfd); return 0 }
        close(wfd)
        var st: Int32 = 0
        waitpid(pid, &st, 0)
        close(reader.fd)
        return (st & 0x7f) == 0 ? (st >> 8) & 0xff : 128 + (st & 0x7f)
    }
}

// MARK: - 自测

var failures = 0
func expect(_ ok: Bool, _ what: String) {
    print(ok ? "通过  \(what)" : "失败  \(what)")
    if !ok { failures += 1 }
}

func selftest() {
    let bridge = need("--bridge"), sock = need("--socket"), sample = need("--sample")
    // 一、现行版（2026-07-28），经小桥：server/discover → tools/list → 做任务。
    let c = Client.bridge(bridge, sock)
    c.modern = ("v6probe-selftest", "2026-07-28")
    let (disc, _) = c.request("server/discover")
    let dr = disc["result"]
    expect(dr?["supportedVersions"]?.array?.first == "2026-07-28" && dr?["resultType"] == "complete",
           "server/discover：支持 2026-07-28，resultType complete")
    expect(dr?["_meta"]?["io.modelcontextprotocol/serverInfo"]?["name"] == "editing-agent" && dr?["capabilities"]?["tools"] != nil &&
           dr?["ttlMs"]?.number != nil && dr?["cacheScope"] != nil, "server/discover：serverInfo、tools 能力、ttlMs、cacheScope")

    let (list, _) = c.request("tools/list")
    let tools = list["result"]?["tools"]?.array ?? []
    let names = Set(tools.compactMap { $0["name"]?.string })
    expect(names == ["import_media", "split_clip", "delete_clip", "add_text", "read_project"], "tools/list 五个工具来自登记表")
    expect(list["result"]?["resultType"] == "complete" && list["result"]?["ttlMs"]?.number != nil, "tools/list：resultType、ttlMs")
    expect(tools.allSatisfy { $0["inputSchema"]?["type"]?.string == "object" && $0["description"]?.string != nil },
           "每个工具有说明和 object 参数结构")
    let imp = tools.first { $0["name"]?.string == "import_media" }
    expect(imp?["inputSchema"]?["required"] == ["path"], "import_media 必填 path")
    expect(tools.first { $0["name"]?.string == "read_project" }?["annotations"]?["readOnlyHint"] == true, "read_project 标只读")

    let (r1, _) = c.call("import_media", ["path": .string(sample)])
    let clip = r1["structuredContent"]?["clip"]?["id"]?.string ?? ""
    expect(r1["isError"] == false && r1["resultType"] == "complete" && r1["structuredContent"]?["seq"] == 1 && !clip.isEmpty,
           "导入：落盘回执 seq 1")
    expect(r1["structuredContent"]?["clip"]?["sourceOut"] == .null, "导入不读内容：时长未知按到结尾")
    let (r2, _) = c.call("split_clip", ["clipId": .string(clip), "at": 3])
    let right = r2["structuredContent"]?["right"]?["id"]?.string ?? ""
    expect(r2["isError"] == false && r2["structuredContent"]?["left"]?["sourceOut"] == 3 &&
           r2["structuredContent"]?["right"]?["start"] == 3, "分割：3 秒处切成两段")
    let (r3, _) = c.call("delete_clip", ["clipId": .string(right)])
    expect(r3["isError"] == false && r3["structuredContent"]?["seq"] == 3, "删除后一段：seq 3")
    let (r4, _) = c.call("add_text", ["text": "测试"])
    expect(r4["isError"] == false && r4["structuredContent"]?["seq"] == 4, "加标题：seq 4")
    let (r5, _) = c.call("read_project")
    expect(verify(r5["structuredContent"] ?? .null, sample), "读工程：一段 0–3 秒、一个标题「测试」")
    expect(r5["structuredContent"]?["seq"] == nil, "读工程不进日志")

    let (e1, _) = c.call("split_clip", ["clipId": .string(clip), "at": 5])
    expect(e1["isError"] == true, "切点在段外：工具报错（isError）")
    let (e2, _) = c.call("split_clip", ["clipId": .string(clip)])
    expect(e2["isError"] == true, "缺参数：工具报错")
    let (e3, _) = c.call("delete_clip", ["clipId": "c999"])
    expect(e3["isError"] == true, "删不存在的段：工具报错")
    let (e4, _) = c.call("import_media", ["path": "relative.mov"])
    expect(e4["isError"] == true, "相对路径：工具报错")
    let (e5, _) = c.call("add_text", ["text": "x", "bogus": 1])
    expect(e5["isError"] == true, "多余参数：工具报错")
    let (e6, _) = c.request("tools/call", ["name": "no_such_tool", "arguments": [:]])
    expect(e6["error"]?["code"] == -32602, "未知工具：-32602")
    let (e7, _) = c.request("no/such/method")
    expect(e7["error"]?["code"] == -32601, "未知方法：-32601")
    let (e8, _) = c.request("tools/list", ["_meta": ["io.modelcontextprotocol/protocolVersion": "1900-01-01"]])
    expect(e8["error"]?["code"] == -32022 && e8["error"]?["data"]?["supported"]?.array?.contains("2025-11-25") == true,
           "不支持的现行版版本：-32022，列出支持的版本")
    c.sendRaw("{not json")
    if let (line, _) = c.reader.next() {
        expect((try? JSON.parse(line))?["error"]?["code"] == -32700, "坏 JSON：-32700")
    }

    // 二、旧版（initialize 握手），直连：同一份工程，命令照样进日志。
    let d = Client.direct(sock)
    let ini = d.initialize("v6probe-legacy")
    expect(ini["result"]?["protocolVersion"]?.string == "2025-11-25" && ini["result"]?["serverInfo"]?["name"] == "editing-agent" &&
           ini["result"]?["capabilities"]?["tools"] != nil, "旧版 initialize：协商到 2025-11-25")
    let (ping, _) = d.request("ping")
    expect(ping["result"] == .object([:]), "旧版：通知不回复，ping 回 {}")
    let (l2, _) = d.request("tools/list")
    expect(l2["result"]?["tools"]?.array?.count == 5 && l2["result"]?["resultType"] == nil, "旧版 tools/list：五个工具，不带现行版字段")
    let (r6, _) = d.call("read_project")
    expect(r6["structuredContent"] == r5["structuredContent"], "两条连接、两代协议看到同一份工程")
    let (a1, _) = d.call("add_text", ["text": "旧版"])
    let (a2, _) = d.call("delete_clip", ["clipId": .string(a1["structuredContent"]?["added"]?["id"]?.string ?? "")])
    expect(a1["structuredContent"]?["seq"] == 5 && a2["structuredContent"]?["seq"] == 6, "旧版改工程：seq 5、6")
    let old = Client.direct(sock)
    let ini2 = old.initialize("v6probe-old", version: "1999-01-01")
    expect(ini2["result"]?["protocolVersion"]?.string == "2025-11-25", "旧版不认识的版本：回旧版里最新的")
    old.finish()
    d.finish()

    expect(c.finish() == 0, "Agent 关 stdin 后小桥退出，退出码 0")
    if let p = spawn(bridge, ["--socket", sock + ".none"]) {
        close(p.stdin); close(p.stdout)
        var st: Int32 = 0
        waitpid(p.pid, &st, 0)
        expect((st >> 8) & 0xff == 69, "应用没开：小桥报错退出（69）")
    }
    print(failures == 0 ? "自测全部通过" : "自测失败 \(failures) 项")
    exit(failures == 0 ? 0 : 1)
}

/// 任务的预期终态：视频轨只剩样片 0–3 秒那一段，文字轨有一个「测试」。
func verify(_ p: JSON, _ sample: String) -> Bool {
    let tracks = p["tracks"]?.array ?? []
    let v = tracks.first { $0["kind"] == "video" }?["clips"]?.array ?? []
    let t = tracks.first { $0["kind"] == "text" }?["clips"]?.array ?? []
    guard v.count == 1, let c = v.first else { return false }
    return c["path"]?.string == sample && c["start"] == 0 && c["end"] == 3 && c["sourceIn"] == 0 &&
        c["sourceOut"] == 3 && t.count == 1 && t[0]["text"] == "测试"
}

func check() {
    let sock = need("--socket"), sample = need("--sample")
    let c = Client.direct(sock)
    c.modern = ("v6probe-check", "2026-07-28")
    let (r, _) = c.call("read_project")
    let p = r["structuredContent"] ?? .null
    print(p.text())
    let ok = verify(p, sample)
    print(ok ? "核对通过：一段样片 0–3 秒，一个标题「测试」" : "核对不通过")
    c.finish()
    exit(ok ? 0 : 1)
}

// MARK: - 计时

func pct(_ v: [UInt64], _ p: Int) -> Double {
    let s = v.sorted()
    return s.isEmpty ? .nan : Double(s[min(s.count - 1, s.count * p / 100)]) / 1e6
}
func ms(_ v: [UInt64]) -> String {
    String(format: "p50 %.3f ms · p95 %.3f ms · p99 %.3f ms · 最大 %.3f ms", pct(v, 50), pct(v, 95), pct(v, 99), pct(v, 100))
}
func us(_ j: JSON?) -> String {
    guard let j else { return "?" }
    return String(format: "p50 %.3f ms · p95 %.3f ms · p99 %.3f ms · 最大 %.3f ms", (j["p50"]?.number ?? .nan) / 1000,
                  (j["p95"]?.number ?? .nan) / 1000, (j["p99"]?.number ?? .nan) / 1000, (j["max"]?.number ?? .nan) / 1000)
}

/// 交替加一段文字、再删掉它：每条都是改工程、进日志的命令，工程大小不变，日志一直在长。
func loop(_ c: Client, _ n: Int) -> [UInt64] {
    var rtt: [UInt64] = []
    rtt.reserveCapacity(n)
    var i = 0
    while rtt.count < n {
        let (a, t1) = c.call("add_text", ["text": .string("压测 \(i)"), "start": 1])
        guard a["isError"] == false, let id = a["structuredContent"]?["added"]?["id"]?.string else {
            fputs("压测失败：\(a.text())\n", stderr); exit(1)
        }
        let (d, t2) = c.call("delete_clip", ["clipId": .string(id)])
        guard d["isError"] == false else { fputs("压测失败：\(d.text())\n", stderr); exit(1) }
        rtt.append(t1); rtt.append(t2); i += 1
    }
    return rtt
}

func bench() {
    let bridge = need("--bridge"), sock = need("--socket"), sample = need("--sample")
    let n = Int(arg("--n") ?? "2000") ?? 2000, starts = Int(arg("--starts") ?? "30") ?? 30
    var out: [String: JSON] = ["n": .number(Double(n))]

    let d = Client.direct(sock)
    d.modern = ("v6probe-bench-direct", "2026-07-28")
    _ = d.call("import_media", ["path": .string(sample), "durationSeconds": 8])
    _ = loop(d, min(100, n))  // 预热
    _ = d.request("editing-agent/stats", ["reset": true])
    let direct = loop(d, n)
    let (s1, _) = d.request("editing-agent/stats", ["reset": true])
    let inApp = s1["result"] ?? .null
    print("应用内（收到请求→日志提交→回复写出），\(n) 条：\(us(inApp["totalUs"]))")
    print("  其中日志提交：\(us(inApp["commitUs"]))")
    print(String(format: "  前 1/10 的 p50 %.3f ms，后 1/10 的 p50 %.3f ms",
                 (inApp["totalP50FirstTenthUs"]?.number ?? .nan) / 1000, (inApp["totalP50LastTenthUs"]?.number ?? .nan) / 1000))
    print("  SQLite：\(inApp["sqlite"]?.text() ?? "?")")
    print("直连套接字往返，\(n) 条：\(ms(direct))")
    out["inApp"] = inApp
    out["directRttMs"] = ["p50": .number(pct(direct, 50)), "p95": .number(pct(direct, 95))]

    let b = Client.bridge(bridge, sock)
    b.modern = ("v6probe-bench-bridge", "2026-07-28")
    _ = loop(b, min(100, n))
    let viaBridge = loop(b, n)
    let (s2, _) = d.request("editing-agent/stats", ["reset": true])
    print("经小桥往返（探针→小桥→应用→小桥→探针），\(n) 条：\(ms(viaBridge))")
    print("  同期应用内：\(us(s2["result"]?["totalUs"]))")
    out["bridgeRttMs"] = ["p50": .number(pct(viaBridge, 50)), "p95": .number(pct(viaBridge, 95))]
    out["bridgeInAppUs"] = s2["result"]?["totalUs"] ?? .null
    b.finish()
    d.finish()

    // 小桥启动到能用：从 posix_spawn 到拿到第一条回复（现行版 server/discover）；再到它退出。
    guard starts > 0 else { print("RESULT \(JSON.object(out).text())"); return }
    var ready: [UInt64] = [], exited: [UInt64] = []
    for i in 0..<starts {
        let t0 = now()
        let c = Client.bridge(bridge, sock)
        c.modern = ("v6probe-start-\(i)", "2026-07-28")
        _ = c.request("server/discover")
        let t1 = now()
        c.finish()
        ready.append(t1 - t0); exited.append(now() - t0)
    }
    print("小桥启动到能用（拉起→server/discover 回复），\(starts) 次：\(ms(ready))")
    print("  拉起→关 stdin 后退出：\(ms(exited))")
    out["bridgeStartMs"] = ["p50": .number(pct(ready, 50)), "p95": .number(pct(ready, 95)), "max": .number(pct(ready, 100))]
    print("RESULT \(JSON.object(out).text())")
}

/// 静盘探针：判断外接盘是不是被别人读写（忙时 fsync 会慢上百倍），计时前后各测一次。
func disk() {
    let path = need("--dir") + "/disk-probe.bin", n = Int(arg("--n") ?? "200") ?? 200
    let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_APPEND, 0o600)
    guard fd >= 0 else { fputs("打不开 \(path)\n", stderr); exit(1) }
    let buf = [UInt8](repeating: 0x5a, count: 4096)
    var t: [UInt64] = []
    for _ in 0..<n {
        let t0 = now()
        guard buf.withUnsafeBytes({ writeAll(fd, $0) }), fsync(fd) == 0 else { fputs("写失败\n", stderr); exit(1) }
        t.append(now() - t0)
    }
    close(fd); unlink(path)
    print(String(format: "DISK %.3f %.3f", pct(t, 50), pct(t, 95)))
}

setvbuf(stdout, nil, _IOLBF, 0)  // 逐行输出，和小桥的 stderr 按时间顺序交错
switch CommandLine.arguments.dropFirst().first {
case "selftest": selftest()
case "bench": bench()
case "check": check()
case "disk": disk()
default:
    fputs("用法：v6probe selftest|bench|check …\n", stderr)
    exit(64)
}
