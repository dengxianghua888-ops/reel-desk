// MCP 协议层（JSON-RPC 2.0），和传输无关：进来一行请求，出去一行回复。两代都认
// （V6 实测 Codex 0.174、Claude Code 2.1.335 都是先探现行版，失败再退回旧版握手）：
// - 现行版 2026-07-28：没有握手，每个请求的 params._meta 自带协议版本和客户端身份；服务端必须实现
//   server/discover；结果带 resultType，清单类结果带 ttlMs、cacheScope，_meta 里报服务端身份；
//   版本不支持回 -32022，data 里列出支持的版本。
// - 旧版（2025-11-25 及更早）：initialize 握手（回协议版本、能力、服务端身份），之后 tools/list、
//   tools/call、ping；notifications/initialized 不回。
// 执行者（日志里的 actor）取客户端自报的 clientInfo：现行版每个请求都可能带，旧版取 initialize 的。
import Foundation

public struct ServerIdentity: Sendable, Equatable {
    public var name: String
    public var title: String
    public var version: String

    public init(name: String, title: String, version: String) {
        self.name = name
        self.title = title
        self.version = version
    }

    public static let standard = ServerIdentity(name: "editing-agent", title: "剪辑 Agent", version: "0.1.0")

    var json: JSONValue { ["name": .string(name), "title": .string(title), "version": .string(version)] }
}

public enum MCPProtocol {
    public static let modernVersions = ["2026-07-28"]
    public static let legacyVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    public static var allVersions: [String] { modernVersions + legacyVersions }
    public static let versionKey = "io.modelcontextprotocol/protocolVersion"
    public static let clientInfoKey = "io.modelcontextprotocol/clientInfo"
    public static let serverInfoKey = "io.modelcontextprotocol/serverInfo"
    /// 日志里没自报身份的客户端记成这个。
    public static let anonymousActor = "agent:未署名客户端"
    /// 清单类结果在客户端缓存多久。工具清单在一次应用运行里不变。
    static let listTTLMs: Int64 = 3_600_000

    static let instructions = "剪辑 Agent 的工程接口。先用 read_project 看轨道和片段 id；时间单位是 flick"
        + "（705600000 个等于 1 秒）。改工程的工具落盘后才返回，结果里的 seq 是日志序号；"
        + "read_changes 读某一步之后别人改了什么，read_journal 读最近几步。"

    /// 「agent:名字 版本」；什么都没报返回 nil。
    static func actor(from clientInfo: JSONValue?) -> String? {
        let parts = [clientInfo?["name"]?.stringValue, clientInfo?["version"]?.stringValue]
            .compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : "agent:" + parts.joined(separator: " ")
    }
}

/// 处理完一行的结果。
public struct MCPReply: Sendable {
    /// 要写回的一行（不含换行）；通知、对方发来的回复没有。
    public let bytes: [UInt8]?
    /// 请求的方法名，tools/call 时还有工具名；解析失败时都是 nil。给计时和连接记录用。
    public let method: String?
    public let tool: String?
}

/// 一条连接一个会话。同一会话的请求由调用方一条一条送进来（等上一条回复了再送下一条）。
public actor MCPSession {
    public let tools: AgentTools
    public let identity: ServerIdentity
    public private(set) var actorName = MCPProtocol.anonymousActor
    /// 最近一个请求用的协议版本；还没收到带版本的请求是 nil。
    public private(set) var protocolVersion: String?

    public init(tools: AgentTools, identity: ServerIdentity = .standard) {
        self.tools = tools
        self.identity = identity
    }

    private struct Request {
        let id: JSONValue
        let modern: Bool
    }

    public func handle(_ line: [UInt8]) async -> MCPReply {
        let message: JSONValue
        do { message = try JSONValue.parse(line) } catch {
            return MCPReply(bytes: errorLine(.null, -32700, "Parse error"), method: nil, tool: nil)
        }
        guard case .object(let obj) = message else {  // 现行规范不支持批量
            return MCPReply(bytes: errorLine(.null, -32600, "Invalid Request"), method: nil, tool: nil)
        }
        let id = obj["id"]
        guard obj["jsonrpc"]?.stringValue == "2.0", let method = obj["method"]?.stringValue else {
            // 对方发来的回复（我们不发请求，不该有）直接忽略。
            if obj["method"] == nil, obj["result"] != nil || obj["error"] != nil { return MCPReply(bytes: nil, method: nil, tool: nil) }
            return MCPReply(bytes: errorLine(id ?? .null, -32600, "Invalid Request"), method: nil, tool: nil)
        }
        let params = obj["params"]?.objectValue ?? [:]
        let toolName = method == "tools/call" ? params["name"]?.stringValue : nil
        guard let id else { return MCPReply(bytes: nil, method: method, tool: nil) }  // 通知不回
        let bytes = await respond(id: id, method: method, params: params)
        return MCPReply(bytes: bytes, method: method, tool: toolName)
    }

    private func respond(id: JSONValue, method: String, params: [String: JSONValue]) async -> [UInt8] {
        let meta = params["_meta"]
        let modern = meta?[MCPProtocol.versionKey]?.stringValue
        if let v = modern {
            guard MCPProtocol.modernVersions.contains(v) else {
                return errorLine(id, -32022, "Unsupported protocol version",
                                 data: ["supported": .array(MCPProtocol.allVersions.map { .string($0) }),
                                        "requested": .string(v)])
            }
            protocolVersion = v
            if let a = MCPProtocol.actor(from: meta?[MCPProtocol.clientInfoKey]) { actorName = a }
        }
        // server/discover 只属于现行版，没带 _meta 也按现行版回。
        let rq = Request(id: id, modern: modern != nil || method == "server/discover")

        switch method {
        case "server/discover":
            return resultLine(rq, ["supportedVersions": .array(MCPProtocol.allVersions.map { .string($0) }),
                                   "capabilities": ["tools": [:]], "instructions": .string(MCPProtocol.instructions)],
                              cacheable: true)
        case "initialize":
            let asked = params["protocolVersion"]?.stringValue ?? ""
            let v = MCPProtocol.legacyVersions.contains(asked) ? asked : MCPProtocol.legacyVersions[0]
            protocolVersion = v
            actorName = MCPProtocol.actor(from: params["clientInfo"]) ?? MCPProtocol.anonymousActor
            return resultLine(rq, ["protocolVersion": .string(v), "capabilities": ["tools": ["listChanged": false]],
                                   "serverInfo": identity.json, "instructions": .string(MCPProtocol.instructions)])
        case "ping":
            return resultLine(rq, [:])
        case "tools/list":
            return resultLine(rq, ["tools": .array(tools.list())], cacheable: true)
        case "tools/call":
            guard let name = params["name"]?.stringValue, !name.isEmpty else {
                return errorLine(id, -32602, "Invalid params: 缺少工具名 name")
            }
            let arguments: [String: JSONValue]
            switch params["arguments"] {
            case nil, .null?: arguments = [:]
            case .object(let o)?: arguments = o
            default: return errorLine(id, -32602, "Invalid params: arguments 要是对象")
            }
            guard let r = await tools.call(name, arguments: arguments, actor: actorName) else {
                return errorLine(id, -32602, "Unknown tool: \(name)")
            }
            var body: [String: JSONValue] = ["content": .array(r.content), "isError": .bool(r.isError)]
            if let s = r.structured { body["structuredContent"] = s }
            return resultLine(rq, body)
        default:
            return errorLine(id, -32601, "Method not found: \(method)")
        }
    }

    /// 现行版的结果带 resultType，可缓存的再带 ttlMs、cacheScope，_meta 里报服务端身份；旧版原样。
    private func resultLine(_ rq: Request, _ result: [String: JSONValue], cacheable: Bool = false) -> [UInt8] {
        var r = result
        if rq.modern {
            r["resultType"] = "complete"
            r["_meta"] = .object([MCPProtocol.serverInfoKey: identity.json])
            if cacheable {
                r["ttlMs"] = .int(MCPProtocol.listTTLMs)
                r["cacheScope"] = "private"
            }
        }
        return JSONValue.object(["jsonrpc": "2.0", "id": rq.id, "result": .object(r)]).bytes
    }

    private func errorLine(_ id: JSONValue, _ code: Int64, _ message: String, data: JSONValue? = nil) -> [UInt8] {
        var e: [String: JSONValue] = ["code": .int(code), "message": .string(message)]
        if let data { e["data"] = data }
        return JSONValue.object(["jsonrpc": "2.0", "id": id, "error": .object(e)]).bytes
    }
}
