// 工具：MCP 的 tools/list、tools/call 背后的那一层，和传输无关（以后应用内助手直接用它）。
//
// - 每条已登记命令自动成为一个工具：名字就是命令名，说明取命令的 summary，参数结构就是命令的
//   paramsSchema 加可选的 request_key。调用把这条命令放进执行者自己的草稿（`performInDraft`），落盘后才返回
//   回执；带相同键和参数重发时回原回执并标 duplicate。工程要等提交建议、用户采用（STATE 第 21、22 条）。
// - 另有几条固定工具：读工程（默认读草稿）、读某一步之后的变化、读日志、撤销、重做（都只管草稿），
//   以及要媒体线的取画面、导入素材、导出（BuiltinTools.swift）；提交建议、读草稿、rebase、丢弃草稿
//   （DraftTools.swift）。命令名和固定工具重名时以命令为准。
// - 参数不对、命令不合法、媒体能力没接上，都回 `isError: true` 的工具结果（模型能看到原因自己改了
//   再调），不当协议错误。
import Foundation
import Kernel

/// 一次工具调用的结果，对应 MCP 的 CallToolResult。
public struct ToolResult: Sendable, Equatable {
    /// MCP 内容块（text、image）。
    public var content: [JSONValue]
    /// 结构化结果；有的话 `content` 里同时放一份它的 JSON 文本。
    public var structured: JSONValue?
    public var isError: Bool

    public init(content: [JSONValue], structured: JSONValue?, isError: Bool) {
        self.content = content
        self.structured = structured
        self.isError = isError
    }

    public static func ok(_ value: JSONValue) -> ToolResult {
        ToolResult(content: [["type": "text", "text": .string(value.text)]], structured: value, isError: false)
    }

    public static func failure(_ message: String) -> ToolResult {
        ToolResult(content: [["type": "text", "text": .string(message)]], structured: nil, isError: true)
    }
}

public final class AgentTools: Sendable {
    public let endpoint: any CommandEndpoint
    public let media: MediaHooks
    let draftReview: @Sendable () throws -> DraftReview
    /// 执行者租约（Assistant/Lease.swift）：用这一份工具的助手、评审板都在这里排。
    public let leases = ActorLeases()

    public init(endpoint: any CommandEndpoint, media: MediaHooks = MediaHooks(),
                draftReview: (@Sendable () throws -> DraftReview)? = nil) {
        self.endpoint = endpoint
        self.media = media
        self.draftReview = draftReview ?? { [review = DraftReview(endpoint)] in review }
    }

    /// tools/list 里的 tools 数组：先是命令生成的，再是固定工具。
    public func list() -> [JSONValue] {
        var seen = Set<String>()
        var out: [JSONValue] = []
        for c in endpoint.commands where seen.insert(c.name).inserted {
            out.append(Self.toolJSON(c))
        }
        for b in BuiltinTool.all where seen.insert(b.name).inserted {
            out.append(b.json)
        }
        return out
    }

    /// 调一个工具；没有这个名字返回 nil（协议层回 -32602）。
    public func call(_ name: String, arguments: [String: JSONValue], actor: String, requestKey: String? = nil) async -> ToolResult? {
        let args = ToolArguments(arguments, requestKey: requestKey)
        if let command = endpoint.commands.first(where: { $0.name == name }) {
            return await perform(command, args, actor: actor)
        }
        guard let tool = BuiltinTool.all.first(where: { $0.name == name }) else { return nil }
        do {
            return try await tool.run(self, args, actor)
        } catch let e as ToolArgumentError {
            return .failure("参数不对：\(e.message)")
        } catch {
            return .failure(Self.describe(error))
        }
    }

    // MARK: 命令

    private func perform(_ command: CommandInfo, _ arguments: ToolArguments, actor: String) async -> ToolResult {
        do {
            let requestKey = try arguments.requestKey()
            var params = arguments.raw
            params.removeValue(forKey: ToolArguments.requestKeyName)
            let receipt = try await endpoint.performInDraft(name: command.name, params: JSONValue.object(params).data,
                                                            actor: actor, requestKey: requestKey)
            return .ok(Self.draftReceiptJSON(receipt))
        } catch let e as ToolArgumentError {
            return .failure("参数不对：\(e.message)")
        } catch let e as KernelError {
            switch e {
            case .draftFull: return .failure("\(e)。草稿和工程都没有改动。" + DraftTools.whenFull)
            case .invalid, .unknownCommand: return .failure("\(e)。草稿和工程都没有改动。")
            case .sqlite: return .failure("没有落盘，草稿和工程都没有改动：\(Self.describe(e))")
            default: return .failure(Self.describe(e))
            }
        } catch {
            return .failure(Self.describe(error))
        }
    }

    /// 命令生成的工具。参数结构解析不出来（内核的 bug）就退成「任意对象」，由内核校验参数。
    static func toolJSON(_ c: CommandInfo) -> JSONValue {
        var schema: JSONValue = ["type": "object"]
        if let parsed = try? JSONValue.parse(c.paramsSchema), parsed.objectValue != nil { schema = parsed }
        return [
            "name": .string(c.name),
            "description": .string("\(c.summary)（放进你的草稿，落盘后才返回；工程要等 propose 提交、用户采用后才改。"
                                   + "结果里 draft 是草稿 id，steps 是草稿现在的步数）"),
            "inputSchema": ToolArguments.withRequestKey(schema),
            "annotations": ["readOnlyHint": false, "destructiveHint": .bool(!c.undoable), "idempotentHint": false,
                            "openWorldHint": false],
        ]
    }

    // MARK: 公用

    /// 草稿的回执：草稿 id、现在几步、基线和这一次的差异。差异是内核给的 JSON 文本，解析成对象放进去；
    /// 解析不了就原样放字符串。
    static func draftReceiptJSON(_ r: DraftReceipt) -> JSONValue {
        receiptJSON(["draft": .int(r.draft), "steps": .int(Int64(r.steps)), "baseline": .int(r.baseline),
                     "diff": embedded(r.diff)], duplicate: r.duplicate)
    }

    /// 只有重发时才加标记，原回执的字段照旧。
    static func receiptJSON(_ fields: [String: JSONValue], duplicate: Bool) -> JSONValue {
        var fields = fields
        if duplicate { fields["duplicate"] = true }
        return .object(fields)
    }

    static func compositeReceipt(_ r: DraftReceipt, discarded: Bool = false) throws -> ToolResult {
        var fields = try r.extra.flatMap { try JSONValue.parse($0).objectValue } ?? [:]
        fields["draft"] = .int(r.draft)
        if discarded { fields["discarded"] = true } else { fields["steps"] = .int(Int64(r.steps)) }
        return .ok(receiptJSON(fields, duplicate: r.duplicate))
    }

    static func embedded(_ jsonText: String) -> JSONValue {
        (try? JSONValue.parse(jsonText)) ?? .string(jsonText)
    }

    /// 只留在本机的日志，默认写标准错误；测试换成自己的。
    @TaskLocal static var log: @Sendable (String) -> Void = { FileHandle.standardError.write(Data("剪辑Agent：\($0)\n".utf8)) }

    /// 回执里的话：我们自己写的错误照原样；库和系统报的原文可能带路径，只按类型给写死的整句，原文写进本机日志。
    static func describe(_ error: any Error) -> String {
        let what: String
        switch error {
        case KernelError.sqlite(let code, _) where code & 0xff == 13: what = "磁盘满了，没做成；请用户腾出空间，再试一次"  // SQLITE_FULL
        case KernelError.sqlite, KernelError.io: what = "读写出错，没做成；再试一次，还不行请用户重新打开作品"
        case KernelError.corrupt: what = "作品库里的内容对不上，没做成；再试一次，还不行请用户重新打开作品"
        case _ where type(of: error) is NSError.Type || error is any CustomNSError:  // CocoaError、POSIXError 等是后一种
            what = "系统报错，没做成；再试一次，还不行请用户重新打开作品"
        default: return original(error)
        }
        log("工具没做成：\(original(error))")
        return what
    }

    /// 错误原文：写日志用，不进回执。
    static func original(_ error: any Error) -> String {
        if let e = error as? LocalizedError, let d = e.errorDescription { return d }
        return String(describing: error)
    }
}

// MARK: - 参数

struct ToolArgumentError: Error {
    let message: String
}

/// 固定工具的参数读取：类型和范围不对就抛 `ToolArgumentError`。
struct ToolArguments: Sendable {
    static let requestKeyName = "request_key"
    let raw: [String: JSONValue]
    private let fallbackKey: String?

    init(_ raw: [String: JSONValue], requestKey: String? = nil) {
        self.raw = raw
        fallbackKey = requestKey
    }

    static func withRequestKey(_ schema: JSONValue) -> JSONValue {
        var schema = schema.objectValue ?? [:]
        var properties = schema["properties"]?.objectValue ?? [:]
        properties[requestKeyName] = ["type": "string", "description": "用同一个键和参数重发时，只返回上次的结果。"]
        schema["properties"] = .object(properties)
        return .object(schema)
    }

    func requestKey() throws -> String? {
        guard let value = raw[Self.requestKeyName] else { return fallbackKey }
        guard let key = value.stringValue else { throw ToolArgumentError(message: "request_key 要是字符串") }
        return key
    }

    func toolRequest(_ tool: String) throws -> ToolRequest {
        let params = raw.filter { $0.key != Self.requestKeyName }
        return ToolRequest(key: try requestKey(), tool: tool, arguments: JSONValue.object(params).text)
    }

    func int(_ key: String, default value: Int64? = nil, in range: ClosedRange<Int64>) throws -> Int64 {
        guard let v = try optionalInt(key, in: range) ?? value else { throw ToolArgumentError(message: "缺少 \(key)") }
        return v
    }

    func optionalInt(_ key: String, in range: ClosedRange<Int64>) throws -> Int64? {
        guard let v = raw[key], v != .null else { return nil }
        guard let i = v.intValue else { throw ToolArgumentError(message: "\(key) 要是整数") }
        guard range.contains(i) else {
            throw ToolArgumentError(message: "\(key) 要在 \(range.lowerBound)…\(range.upperBound) 之间，收到 \(i)")
        }
        return i
    }

    func string(_ key: String) throws -> String {
        guard let s = try optionalString(key), !s.isEmpty else { throw ToolArgumentError(message: "缺少 \(key)") }
        return s
    }

    func optionalString(_ key: String) throws -> String? {
        guard let v = raw[key], v != .null else { return nil }
        guard let s = v.stringValue else { throw ToolArgumentError(message: "\(key) 要是字符串") }
        return s
    }
}
