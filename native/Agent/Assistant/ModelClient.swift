// 应用内助手向下要的模型接口：一次请求发系统提示、对话和工具清单，回一条助手消息。
//
// 内容块沿用 Messages API 的形状（text、image、tool_use、tool_result、thinking……），用 `JSONValue` 原样存：
// 模型回的内容块（含 thinking 块和它的签名）下一轮一字不改地放回对话里——模型要求这样，改了或删了中间的块，
// 它的推理会被丢掉或请求被拒。实现有两个：`AnthropicClient`（HTTPS 连 Anthropic）和快测里按脚本回复的假模型。
import Foundation

public protocol ModelClient: Sendable {
    /// 发一次请求，回模型的这一条消息。网络、鉴权、限流都抛 `ModelError`，不在这里重试。
    func send(_ request: ModelRequest) async throws -> ModelResponse
}

public struct ModelRequest: Sendable, Equatable {
    public var system: String
    public var messages: [ModelMessage]
    public var tools: [ModelTool]
    /// 这次请求的 effort（low、medium、high、xhigh、max）；nil 用客户端的设置。助手库里每个助手可以不同。
    public var effort: String?

    public init(system: String, messages: [ModelMessage], tools: [ModelTool], effort: String? = nil) {
        self.system = system
        self.messages = messages
        self.tools = tools
        self.effort = effort
    }
}

public struct ModelMessage: Sendable, Equatable {
    public enum Role: String, Sendable {
        case user
        case assistant
    }

    public var role: Role
    public var content: [JSONValue]

    public init(role: Role, content: [JSONValue]) {
        self.role = role
        self.content = content
    }

    public var json: JSONValue { ["role": .string(role.rawValue), "content": .array(content)] }
}

public struct ModelTool: Sendable, Equatable {
    public var name: String
    public var description: String
    public var inputSchema: JSONValue

    public init(name: String, description: String, inputSchema: JSONValue) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
    }

    public var json: JSONValue {
        ["name": .string(name), "description": .string(description), "input_schema": inputSchema]
    }
}

public struct ModelResponse: Sendable, Equatable {
    public var content: [JSONValue]
    /// end_turn、tool_use、max_tokens、stop_sequence、pause_turn、refusal。
    public var stopReason: String
    /// 拒绝时的类别（stop_details.category），只供显示；可能为空。
    public var refusalCategory: String?
    /// 实际写这条回复的模型（回复体顶层的 model）。开了拒绝兜底时可能不是请求的那个。
    public var model: String?
    /// 由兜底的模型回答：原模型被安全分类器拒了，服务端换模型重跑（usage.iterations 里有 fallback_message）。
    /// 不看 fallback 内容块：换过模型以后一小时内的后续请求直接由兜底模型回答，回复里没有那个块。
    public var fellBack: Bool

    public init(content: [JSONValue], stopReason: String, refusalCategory: String? = nil, model: String? = nil,
                fellBack: Bool = false) {
        self.content = content
        self.stopReason = stopReason
        self.refusalCategory = refusalCategory
        self.model = model
        self.fellBack = fellBack
    }

    /// 从 Messages API 的回复体读。
    public init(json: JSONValue) throws {
        guard let content = json["content"]?.arrayValue, let stop = json["stop_reason"]?.stringValue else {
            throw ModelError.badResponse("回复里没有 content 或 stop_reason")
        }
        let iterations = json["usage"]?["iterations"]?.arrayValue ?? []
        self.init(content: content, stopReason: stop, refusalCategory: json["stop_details"]?["category"]?.stringValue,
                  model: json["model"]?.stringValue, fellBack: iterations.contains { $0["type"] == "fallback_message" })
    }

    /// 这条消息里要调的工具：(id, 名字, 参数)。
    public var toolUses: [(id: String, name: String, input: JSONValue)] {
        content.compactMap { b in
            guard b["type"] == "tool_use", let id = b["id"]?.stringValue, let name = b["name"]?.stringValue else { return nil }
            return (id, name, b["input"] ?? [:])
        }
    }

    /// 文字块连起来。
    public var text: String {
        content.compactMap { $0["type"] == "text" ? $0["text"]?.stringValue : nil }.joined(separator: "\n")
    }
}

/// 常用内容块。
public enum ContentBlock {
    public static func text(_ s: String) -> JSONValue { ["type": "text", "text": .string(s)] }

    public static func toolUse(id: String, name: String, input: JSONValue) -> JSONValue {
        ["type": "tool_use", "id": .string(id), "name": .string(name), "input": input]
    }

    public static func toolResult(id: String, content: [JSONValue], isError: Bool) -> JSONValue {
        ["type": "tool_result", "tool_use_id": .string(id), "content": .array(content), "is_error": .bool(isError)]
    }

    public static func image(base64 data: String, mimeType: String) -> JSONValue {
        ["type": "image", "source": ["type": "base64", "media_type": .string(mimeType), "data": .string(data)]]
    }
}

/// 模型请求失败。文本里不会有密钥（`AnthropicClient` 抛出前替换掉）。
public enum ModelError: Error, Equatable, CustomStringConvertible, LocalizedError {
    /// 取不到密钥，或取到空的。
    case missingKey
    /// 地址不是 HTTPS（只往外发 HTTPS，不变量第 3 条）。
    case insecureEndpoint(String)
    /// 服务端回了错误：HTTP 状态、错误类型（如 rate_limit_error）、说明、请求号。
    case http(status: Int, type: String, message: String, requestID: String?)
    /// 网络层出错，包括超时。
    case transport(String)
    case badResponse(String)

    public var description: String {
        switch self {
        case .missingKey: return "没有模型服务的密钥：请先在设置里填好"
        case .insecureEndpoint(let url): return "模型服务地址不是 HTTPS，不发：\(url)"
        case .http(let status, let type, let message, let id):
            return "模型服务出错（HTTP \(status)，\(type)）：\(message)" + (id.map { "，请求号 \($0)" } ?? "")
        case .transport(let m): return "连不上模型服务：\(m)"
        case .badResponse(let m): return "模型服务的回复读不懂：\(m)"
        }
    }

    public var errorDescription: String? { description }

    /// 把文本里出现的 `secret` 换掉。
    func redacting(_ secret: String) -> ModelError {
        guard !secret.isEmpty else { return self }
        func r(_ s: String) -> String { s.replacingOccurrences(of: secret, with: "***") }
        switch self {
        case .missingKey: return self
        case .insecureEndpoint(let u): return .insecureEndpoint(r(u))
        case .http(let status, let type, let message, let id): return .http(status: status, type: r(type), message: r(message),
                                                                           requestID: id.map(r))
        case .transport(let m): return .transport(r(m))
        case .badResponse(let m): return .badResponse(r(m))
        }
    }
}
