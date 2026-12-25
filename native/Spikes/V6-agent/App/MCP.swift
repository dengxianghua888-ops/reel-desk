// V6 验证 · MCP（JSON-RPC 2.0），两代都认（规范里叫 dual-era）：
// - 现行版 2026-07-28：无握手，每个请求的 _meta 自带版本、客户端身份；server/discover 必须实现；结果带 resultType。
// - 旧版 2025-11-25 及更早：initialize 握手，之后 tools/list、tools/call。
// 工具清单由命令登记表生成；tools/call 就是执行一条命令。
import Darwin
import SQLite3

let modernVersions = ["2026-07-28"]
let legacyVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
let allVersions = modernVersions + legacyVersions
private let mVersion = "io.modelcontextprotocol/protocolVersion"
private let mClient = "io.modelcontextprotocol/clientInfo"
private let mServer = "io.modelcontextprotocol/serverInfo"
private let serverInfo: JSON = ["name": "editing-agent", "title": "剪辑 Agent（V6 验证）", "version": "0.0.1-v6"]
private let instructions = "剪辑 Agent 的工程接口。先 read_project 看轨道和各段 id；每条改工程的命令落盘后才返回，返回里的 seq 是日志序号。"

/// 一条连接一个会话。旧版的执行者名取自 initialize；现行版每个请求自带。
final class Session {
    var actor = "未署名客户端"
    var protocolVersion = "?"
    var seen: [String] = []  // 收到的方法和工具，按顺序；断开时打到 stderr 作连接记录
    func note(_ s: String) {
        if seen.count < 40 { seen.append(s) } else if seen.count == 40 { seen.append("…") }
    }
}

/// 一个请求的上下文。
struct Req { let id: JSON; let modern: Bool; let actor: String }

/// 一次请求的计时，只对改工程的 tools/call 记。
struct Timing { var planNs: UInt64 = 0; var commitNs: UInt64 = 0 }

@inline(__always) func nowNs() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

private func actorName(_ ci: JSON?) -> String? {
    let s = [ci?["name"]?.string, ci?["version"]?.string].compactMap { $0 }.joined(separator: " ")
    return s.isEmpty ? nil : s
}

final class MCPServer {
    let project = Project()
    let journal: Journal
    private let lock = NSLockLite()
    private var samples: [(total: UInt64, plan: UInt64, commit: UInt64)] = []

    init(journal: Journal) {
        self.journal = journal
        samples.reserveCapacity(1 << 16)
    }

    /// 处理一行请求。返回要写回的一行（不含换行）；通知返回 nil。timing 非 nil 表示这次改了工程。
    func handle(_ line: ArraySlice<UInt8>, _ s: Session) -> (reply: [UInt8]?, timing: Timing?) {
        guard let msg = try? JSON.parse(line) else { return (error(.null, -32700, "Parse error"), nil) }
        guard let obj = msg.object, obj["jsonrpc"]?.string == "2.0", let method = obj["method"]?.string else {
            return (error(msg["id"] ?? .null, -32600, "Invalid Request"), nil)
        }
        let params = obj["params"]?.object ?? [:]
        let meta = params["_meta"]
        let modern = meta?[mVersion]?.string
        let asked = modern ?? params["protocolVersion"]?.string
        s.note(method == "tools/call" ? "tools/call:\(params["name"]?.string ?? "?")"
               : asked.map { "\(method)(要 \($0))" } ?? method)
        guard let id = obj["id"] else { return (nil, nil) }  // 通知：initialized、cancelled 等，不回

        if let v = modern {  // 现行版：每个请求自己报版本，不支持就回 -32022
            guard modernVersions.contains(v) else {
                return (error(id, -32022, "Unsupported protocol version", data: ["supported": .array(allVersions.map { .string($0) }),
                                                                                  "requested": .string(v)]), nil)
            }
            s.protocolVersion = v
            if let a = actorName(meta?[mClient]) { s.actor = a }
        }
        let rq = Req(id: id, modern: modern != nil, actor: s.actor)

        switch method {
        case "server/discover":
            return (result(rq, ["supportedVersions": .array(allVersions.map { .string($0) }),
                                "capabilities": ["tools": [:]], "instructions": .string(instructions)], cacheable: true), nil)
        case "initialize":
            let v = asked ?? ""
            s.protocolVersion = legacyVersions.contains(v) ? v : legacyVersions[0]
            s.actor = actorName(params["clientInfo"]) ?? "未署名客户端"
            return (result(rq, ["protocolVersion": .string(s.protocolVersion), "capabilities": ["tools": ["listChanged": false]],
                                "serverInfo": serverInfo, "instructions": .string(instructions)]), nil)
        case "ping":  // 旧版才有；现行版已删，留着无害
            return (result(rq, [:]), nil)
        case "tools/list":
            return (result(rq, ["tools": .array(registry.map(toolJSON))], cacheable: true), nil)
        case "tools/call":
            guard let name = params["name"]?.string, let spec = registry.first(where: { $0.name == name }) else {
                return (error(id, -32602, "Unknown tool: \(params["name"]?.string ?? "")"), nil)
            }
            return call(spec, params["arguments"]?.object ?? [:], rq)
        case "editing-agent/stats":  // 只给计时用，不在工具清单里，不改工程
            return (result(rq, stats(reset: params["reset"]?.bool ?? false)), nil)
        default:
            return (error(id, -32601, "Method not found: \(method)"), nil)
        }
    }

    private func call(_ spec: CommandSpec, _ args: [String: JSON], _ rq: Req) -> ([UInt8]?, Timing?) {
        do { try spec.validate(args) } catch let e as CommandError { return (toolError(rq, e.message), nil) } catch {}
        lock.lock()
        defer { lock.unlock() }
        let t0 = nowNs()
        let plan: Plan
        do { plan = try spec.plan(project, args) } catch let e as CommandError {
            return (toolError(rq, e.message), nil)
        } catch { return (toolError(rq, "\(error)"), nil) }
        switch plan {
        case .read(let snap):
            return (toolResult(rq, snap), nil)
        case .change(let change, let res):
            let t1 = nowNs()
            let seq: Int64
            do {
                seq = try journal.append(at: wallSeconds(), actor: rq.actor, command: spec.name,
                                         params: JSON.object(args).bytes(), diff: change.diff(project).bytes(),
                                         undoable: spec.undoable)
            } catch let e as CommandError {
                return (toolError(rq, "没有落盘，工程未改：\(e.message)"), nil)
            } catch { return (toolError(rq, "没有落盘，工程未改：\(error)"), nil) }
            let t2 = nowNs()
            change.apply(to: project)  // 落盘之后才改内存里的文档
            var r = res.object ?? [:]
            r["seq"] = .number(Double(seq))
            r["undoable"] = .bool(spec.undoable)
            return (toolResult(rq, .object(r)), Timing(planNs: t1 - t0, commitNs: t2 - t1))
        }
    }

    /// 连接线程在回复写出之后调用：total 是从读到请求到回复写完。
    func record(total: UInt64, _ t: Timing) {
        lock.lock(); samples.append((total, t.planNs, t.commitNs)); lock.unlock()
    }

    private func stats(reset: Bool) -> [String: JSON] {
        lock.lock()
        defer { if reset { samples.removeAll(keepingCapacity: true) }; lock.unlock() }
        func pct(_ v: [UInt64], _ p: Int) -> JSON {
            v.isEmpty ? .null : .number(Double(v[min(v.count - 1, v.count * p / 100)]) / 1000)
        }
        let total = samples.map(\.total).sorted(), commit = samples.map(\.commit).sorted()
        let plan = samples.map(\.plan).sorted()
        let tenth = max(1, samples.count / 10)
        let first = samples.prefix(tenth).map(\.total).sorted(), last = samples.suffix(tenth).map(\.total).sorted()
        return ["count": .number(Double(samples.count)),
                "totalUs": ["p50": pct(total, 50), "p95": pct(total, 95), "p99": pct(total, 99), "max": pct(total, 100)],
                "commitUs": ["p50": pct(commit, 50), "p95": pct(commit, 95), "p99": pct(commit, 99), "max": pct(commit, 100)],
                "planUs": ["p50": pct(plan, 50), "p95": pct(plan, 95)],
                "totalP50FirstTenthUs": pct(first, 50), "totalP50LastTenthUs": pct(last, 50),
                "sqlite": ["journal_mode": .string(journal.pragma("journal_mode")),
                           "synchronous": .string(journal.pragma("synchronous")),
                           "fullfsync": .string(journal.pragma("fullfsync")),
                           "version": .string(sqliteVersion())]]
    }

    private func toolJSON(_ c: CommandSpec) -> JSON {
        let undo = c.mutates ? (c.undoable ? "可撤销。" : "不可撤销。") : "只读。"
        return ["name": .string(c.name), "title": .string(c.title), "description": .string("\(c.title)：\(c.summary)\(undo)"),
                "inputSchema": c.inputSchema,
                "annotations": ["title": .string(c.title), "readOnlyHint": .bool(!c.mutates),
                                "destructiveHint": .bool(c.name == "delete_clip"), "idempotentHint": .bool(!c.mutates),
                                "openWorldHint": false]]
    }

    /// 现行版的结果要带 resultType，可缓存的再带 ttlMs、cacheScope；_meta 里报服务端身份。旧版原样。
    private func result(_ rq: Req, _ r: [String: JSON], cacheable: Bool = false) -> [UInt8] {
        var r = r
        if rq.modern {
            r["resultType"] = "complete"
            r["_meta"] = [mServer: serverInfo]
            if cacheable { r["ttlMs"] = 3_600_000; r["cacheScope"] = "private" }
        }
        return JSON.object(["jsonrpc": "2.0", "id": rq.id, "result": .object(r)]).bytes()
    }
    private func error(_ id: JSON, _ code: Int, _ m: String, data: JSON? = nil) -> [UInt8] {
        var e: [String: JSON] = ["code": .number(Double(code)), "message": .string(m)]
        if let data { e["data"] = data }
        return JSON.object(["jsonrpc": "2.0", "id": id, "error": .object(e)]).bytes()
    }
    private func toolResult(_ rq: Req, _ r: JSON) -> [UInt8] {
        result(rq, ["content": [["type": "text", "text": .string(r.text())]], "structuredContent": r, "isError": false])
    }
    private func toolError(_ rq: Req, _ m: String) -> [UInt8] {
        result(rq, ["content": [["type": "text", "text": .string(m)]], "isError": true])
    }
}

func wallSeconds() -> Double { var ts = timespec(); clock_gettime(CLOCK_REALTIME, &ts); return Double(ts.tv_sec) + Double(ts.tv_nsec) / 1e9 }

func sqliteVersion() -> String { String(cString: sqlite3_libversion()) }

/// pthread 互斥锁的薄封装（不引 Foundation 的 NSLock）。
final class NSLockLite {
    private let m = UnsafeMutablePointer<pthread_mutex_t>.allocate(capacity: 1)
    init() { pthread_mutex_init(m, nil) }
    func lock() { pthread_mutex_lock(m) }
    func unlock() { pthread_mutex_unlock(m) }
}
