// `ModelClient` 的 Anthropic Messages API 实现：POST https://api.anthropic.com/v1/messages。只往外发 HTTPS，
// 本机不开任何服务（不变量第 3 条）。接口按 claude-api 技能（2026-12 版）核对：
// - 请求头：x-api-key、anthropic-version: 2026-10-21、content-type；开了拒绝兜底再加
//   anthropic-beta: server-side-fallback-2026-07-01。
// - 请求体：model（默认 claude-opus-5-5）、max_tokens、system、messages、tools（name、description、input_schema）、
//   output_config.effort（Opus 5.5 不写时是 medium，这里写明）、顶层 cache_control（系统提示和工具清单不变，
//   自动缓存这段前缀）、fallbacks: "default"（安全分类器误拒时，服务端换推荐的模型重跑同一个请求）。
//   不发 thinking（Opus 5.5 思考常开，发 disabled 或预算是 400），不发 temperature 这类采样参数（这个版本 400）。
// - 回复：content 内容块、stop_reason、拒绝时 stop_details.category。错误体是
//   {"type":"error","error":{"type","message"},"request_id"}。
// - 不重试、不流式：超时、限流、过载都原样报错给上层，正确性不靠超时（不变量第 6 条）。
//
// 密钥：每次请求前调调用方给的闭包取（以后界面从钥匙串取），只放进请求头。不写日志、不存盘（会话用
// ephemeral，不落缓存和 cookie），错误文本里万一出现也替换掉。
import Foundation

public struct AnthropicConfig: Sendable {
    public static let apiVersion = "2026-10-21"
    public static let fallbackBeta = "server-side-fallback-2026-07-01"

    public var model = "claude-opus-5-5"
    /// low、medium、high、xhigh、max。
    public var effort = "medium"
    public var maxTokens = 16000
    public var endpoint = URL(string: "https://api.anthropic.com/v1/messages")!
    /// 一次请求最多等多久，秒；到了按网络错误报。
    public var timeout: TimeInterval = 600
    /// 安全分类器拒绝时，服务端换推荐的模型重跑（fallbacks: "default"）。
    public var fallbacks = true

    public init() {}
}

/// 发 HTTP 请求的那一层：返回响应体和状态码。默认 `URLSessionTransport`；快测换成本地假的，不连网。
public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, Int)
}

public struct URLSessionTransport: HTTPTransport {
    private let session: URLSession

    public init() { session = URLSession(configuration: .ephemeral) }

    public func send(_ request: URLRequest) async throws -> (Data, Int) {
        let (data, response) = try await session.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }
}

public struct AnthropicClient: ModelClient {
    public let config: AnthropicConfig
    private let transport: any HTTPTransport
    private let apiKey: @Sendable () async throws -> String

    public init(config: AnthropicConfig = AnthropicConfig(), transport: any HTTPTransport = URLSessionTransport(),
                apiKey: @escaping @Sendable () async throws -> String) {
        self.config = config
        self.transport = transport
        self.apiKey = apiKey
    }

    public func send(_ request: ModelRequest) async throws -> ModelResponse {
        guard config.endpoint.scheme?.lowercased() == "https" else {
            throw ModelError.insecureEndpoint(config.endpoint.absoluteString)
        }
        let key: String
        do { key = try await apiKey() } catch { throw ModelError.missingKey }
        guard !key.isEmpty else { throw ModelError.missingKey }
        let http = httpRequest(request, key: key)
        try Task.checkCancellation()
        do {
            let (data, status) = try await transport.send(http)
            let json: JSONValue
            do { json = try JSONValue.parse(data) } catch {
                guard status == 200 else {
                    throw ModelError.http(status: status, type: "unparsable", message: Self.snippet(data), requestID: nil)
                }
                throw ModelError.badResponse("不是 JSON：\(Self.snippet(data))")
            }
            guard status == 200 else {
                throw ModelError.http(status: status, type: json["error"]?["type"]?.stringValue ?? "unknown",
                                      message: json["error"]?["message"]?.stringValue ?? Self.snippet(data),
                                      requestID: json["request_id"]?.stringValue)
            }
            // 回显的密钥不能进入对话、日志或工具参数。保留模型内容块及其签名的完整性，整条拒收。
            guard !Self.contains(key, in: json) else { throw ModelError.badResponse("回复包含密钥，已丢弃") }
            return try ModelResponse(json: json)
        } catch let e as ModelError {
            throw e.redacting(key)
        } catch let e as URLError where e.code == .timedOut {
            throw ModelError.transport("等了 \(Int(config.timeout)) 秒没有回复，按网络错误处理")
        } catch {
            throw ModelError.transport(String(describing: error)).redacting(key)
        }
    }

    /// 发出去的请求。只在这里碰密钥：放进 x-api-key 头，不进地址和请求体。
    func httpRequest(_ request: ModelRequest, key: String) -> URLRequest {
        var http = URLRequest(url: config.endpoint, timeoutInterval: config.timeout)
        http.httpMethod = "POST"
        http.setValue("application/json", forHTTPHeaderField: "content-type")
        http.setValue(key, forHTTPHeaderField: "x-api-key")
        http.setValue(AnthropicConfig.apiVersion, forHTTPHeaderField: "anthropic-version")
        if config.fallbacks { http.setValue(AnthropicConfig.fallbackBeta, forHTTPHeaderField: "anthropic-beta") }
        http.httpBody = body(request).data
        return http
    }

    func body(_ request: ModelRequest) -> JSONValue {
        var o: [String: JSONValue] = [
            "model": .string(config.model), "max_tokens": .int(Int64(config.maxTokens)), "system": .string(request.system),
            "messages": .array(request.messages.map(\.json)), "output_config": ["effort": .string(request.effort ?? config.effort)],
            "cache_control": ["type": "ephemeral"],
        ]
        if !request.tools.isEmpty { o["tools"] = .array(request.tools.map(\.json)) }
        if config.fallbacks { o["fallbacks"] = "default" }
        return .object(o)
    }

    private static func snippet(_ data: Data) -> String { String(decoding: data.prefix(300), as: UTF8.self) }

    private static func contains(_ key: String, in value: JSONValue) -> Bool {
        switch value {
        case .string(let text): return text.contains(key)
        case .array(let elements): return elements.contains { contains(key, in: $0) }
        case .object(let fields): return fields.contains { $0.key.contains(key) || contains(key, in: $0.value) }
        default: return false
        }
    }
}
