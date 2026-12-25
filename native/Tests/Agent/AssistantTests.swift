// 应用内助手：按脚本回复的本地假模型（含工具调用）跑完整循环，不连网、不用真密钥。核对：只进草稿、对话只往后加、
// 同意范围、Messages API 的请求形状，以及密钥不出现在日志、错误文本、对话和工程库里。
import Agent
import Foundation
import Kernel
import Testing

/// 按脚本一条条回复的模型，记下收到的每个请求。
actor ScriptedModel: ModelClient {
    private var script: [ModelResponse]
    private(set) var requests: [ModelRequest] = []

    init(_ script: [ModelResponse]) { self.script = script }

    func send(_ request: ModelRequest) async throws -> ModelResponse {
        requests.append(request)
        guard !script.isEmpty else { throw TestError("脚本用完了") }
        return script.removeFirst()
    }

    func append(_ more: [ModelResponse]) { script += more }
}

/// 只同意给定的范围，记下每次问了什么。
actor Gate: ConsentGate {
    let allow: Set<DataScope>
    private(set) var asked: [Set<DataScope>] = []

    init(allow: Set<DataScope>) { self.allow = allow }

    func request(_ scopes: Set<DataScope>) async -> Set<DataScope> {
        asked.append(scopes)
        return scopes.intersection(allow)
    }
}

/// 按脚本回 HTTP 的传输层，记下发出的请求。
actor Replies {
    private var script: [@Sendable () throws -> (Data, Int)]
    private(set) var requests: [URLRequest] = []

    init(_ script: [@Sendable () throws -> (Data, Int)]) { self.script = script }

    func next(_ request: URLRequest) throws -> (Data, Int) {
        requests.append(request)
        guard !script.isEmpty else { throw TestError("脚本用完了") }
        return try script.removeFirst()()
    }
}

struct ScriptedTransport: HTTPTransport {
    let replies: Replies
    func send(_ request: URLRequest) async throws -> (Data, Int) { try await replies.next(request) }
}

final class LogSink: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func add(_ s: String) { lock.withLock { lines.append(s) } }
    var text: String { lock.withLock { lines.joined(separator: "\n") } }
}

struct FailingFrames: FrameProvider {
    let path: String
    func frame(_ document: Document, at time: Ticks, maxDimension: Int) async throws -> FrameImage {
        throw TestError("读不了 \(path)")
    }
}

func message(_ content: [JSONValue], stop: String = "tool_use", extra: [String: JSONValue] = [:]) -> JSONValue {
    let base: [String: JSONValue] = ["id": "msg_1", "type": "message", "role": "assistant", "model": "claude-opus-5-5",
                                     "content": .array(content), "stop_reason": .string(stop),
                                     "usage": ["input_tokens": 1, "output_tokens": 1]]
    return .object(base.merging(extra) { _, b in b })
}

/// tool_result 块里文字块的内容连起来。
func inner(_ block: JSONValue) -> String {
    (block["content"]?.arrayValue ?? []).compactMap { $0["text"]?.stringValue }.joined(separator: "\n")
}

func http(_ status: Int, _ body: JSONValue) -> @Sendable () throws -> (Data, Int) { { (body.data, status) } }

@Suite struct AssistantTests {
    let all = Set(DataScope.allCases)

    /// 一条消息：读工程、放片段、提交；thinking 块原样放回，对话只往后加；工程不动，等用户采用。
    @Test func scriptedLoopDraftsAndProposes() async throws {
        let rig = try await Rig(start: false)
        let first = ModelResponse(content: [["type": "thinking", "thinking": "", "signature": "sig-1"],
                                            ContentBlock.toolUse(id: "u1", name: "read_project", input: [:]),
                                            ContentBlock.toolUse(id: "u2", name: "insert_clip", input: .object(insertArgs("c1")))],
                                  stopReason: "tool_use")
        let model = ScriptedModel([first,
                                   ModelResponse(content: [ContentBlock.toolUse(id: "u3", name: "propose", input: ["title": "放一段"])],
                                                 stopReason: "tool_use"),
                                   ModelResponse(content: [ContentBlock.text("放好了，等你采用。")], stopReason: "end_turn")])
        let gate = Gate(allow: all)
        let assistant = Assistant(model: model, tools: rig.tools, consent: gate)
        let reply = try await assistant.send("在开头放一段")
        #expect(reply.text == "放好了，等你采用。" && reply.stopReason == "end_turn")
        #expect(reply.toolCalls.map(\.name) == ["read_project", "insert_clip", "propose"])
        #expect(reply.toolCalls.allSatisfy { !$0.isError && $0.withheld.isEmpty })
        #expect(try rig.journalCount() == 1)
        let drafts = await rig.endpoint.liveDrafts()
        #expect(drafts.map(\.actor) == ["agent:assistant"] && drafts.map(\.status) == [.pending])

        let requests = await model.requests
        #expect(requests.count == 3)
        for (a, b) in zip(requests, requests.dropFirst()) {
            #expect(Array(b.messages.prefix(a.messages.count)) == a.messages)
            #expect(a.system == b.system && a.tools == b.tools)
        }
        #expect(requests[1].messages[1] == ModelMessage(role: .assistant, content: first.content))
        let results = requests[1].messages[2].content
        #expect(results.map { $0["tool_use_id"] } == ["u1", "u2"])
        #expect(results.allSatisfy { $0["type"] == "tool_result" && $0["is_error"] == false })
        #expect(results[0]["content"]?.arrayValue?.first?["text"]?.stringValue?.contains("\"tracks\"") == true)
        let names = requests[0].tools.map(\.name)
        #expect(names.contains("propose") && names.contains("insert_clip") && !names.contains("adopt_draft"))
        // a1 登记了、还没放上时间线：read_project 只带这一页片段用到的素材，没有路径，不问素材路径。
        #expect(await gate.asked == [[.projectStructure]])
        let done = requests[2].messages + [ModelMessage(role: .assistant, content: [ContentBlock.text("放好了，等你采用。")])]
        #expect(await assistant.history == done)

        // 拒绝：不放进对话，回类别给界面。
        await model.append([ModelResponse(content: [], stopReason: "refusal", refusalCategory: "cyber")])
        let refused = try await assistant.send("再来")
        #expect(refused.stopReason == "refusal" && refused.refusalCategory == "cyber" && refused.toolCalls.isEmpty)
        #expect(await assistant.history == done + [ModelMessage(role: .user, content: [ContentBlock.text("再来")])])
    }

    /// 没同意的范围不发、告诉模型；同一条消息里拒绝过的不再问，下一条消息再问；同意过的整个会话不再问。
    @Test func deniedScopesAreWithheldAndTheModelIsTold() async throws {
        let rig = try await Rig(start: false, asset: false)  // a1 自己登记，路径要用这里的
        rig.media.frames = FakeFrames()
        let path = "/Volumes/私人/素材/婚礼.mov"
        let media = MediaInfo(duration: second, width: 1920, height: 1080, frameDuration: second / 25, variableFrameRate: false,
                              codec: "avc1", bitDepth: 8, transfer: "BT.709", primaries: "BT.709", matrix: "BT.709",
                              rotation: 0, hasAudio: true)
        _ = try await rig.endpoint.perform(ImportAsset(asset: Asset(id: "a1", path: path, bookmark: Data([1, 2, 3]), size: 10,
                                                                    modified: 1, fingerprint: "00112233aabbccdd", media: media)),
                                           actor: "user")
        // 放上时间线，read_project 才带它的路径。
        _ = try await rig.endpoint.perform(name: "insert_clip", params: JSONValue.object(insertArgs("c1")).data, actor: "user")
        let model = ScriptedModel([
            ModelResponse(content: [ContentBlock.toolUse(id: "u1", name: "read_project", input: [:]),
                                    ContentBlock.toolUse(id: "u2", name: "read_frame", input: ["at": 0])], stopReason: "tool_use"),
            ModelResponse(content: [ContentBlock.toolUse(id: "u3", name: "read_journal", input: [:])], stopReason: "tool_use"),
            ModelResponse(content: [ContentBlock.text("好")], stopReason: "end_turn"),
        ])
        let gate = Gate(allow: [.projectStructure])
        let assistant = Assistant(model: model, tools: rig.tools, consent: gate)
        let reply = try await assistant.send("看看工程")
        #expect(reply.toolCalls.map(\.withheld) == [[.mediaPaths], [.frames], [.mediaPaths]])
        #expect(await gate.asked == [[.projectStructure, .mediaPaths, .frames]])

        let requests = await model.requests
        let round1 = requests[1].messages[2].content
        #expect(!inner(round1[0]).contains(path) && inner(round1[0]).contains("用户没同意发送素材路径"))
        #expect(inner(round1[0]).contains("\"a1\""))  // 工程结构照发
        let frame = try #require(round1[1]["content"]?.arrayValue)
        #expect(!frame.contains { $0["type"] == "image" } && frame.first?["text"]?.stringValue?.contains("用户没同意") == true)
        let journal = requests[2].messages[4].content[0]
        #expect(inner(journal).contains("import_asset") && !inner(journal).contains(path) && !inner(journal).contains("AQID"))

        // 下一条消息：结构已同意不再问；路径重新问，还是不同意。报错文字里的路径也换掉。
        rig.media.frames = FailingFrames(path: path)
        await model.append([ModelResponse(content: [ContentBlock.toolUse(id: "u4", name: "read_frame", input: ["at": 0])],
                                          stopReason: "tool_use"),
                            ModelResponse(content: [ContentBlock.text("读不了")], stopReason: "end_turn")])
        _ = try await assistant.send("再看一帧")
        #expect(await gate.asked.last == [.mediaPaths])
        let failed = try #require(await model.requests.last?.messages.last?.content.first)
        #expect(failed["is_error"] == true && inner(failed).contains("读不了") && !inner(failed).contains(path))
        #expect(await assistant.granted == [.projectStructure])

        // 工程结构也不同意：整个结果不发，只说用户没同意。
        let strict = Gate(allow: [])
        let other = ScriptedModel([ModelResponse(content: [ContentBlock.toolUse(id: "v1", name: "read_project", input: [:])],
                                                 stopReason: "tool_use"),
                                   ModelResponse(content: [ContentBlock.text("好")], stopReason: "end_turn")])
        _ = try await Assistant(model: other, tools: rig.tools, consent: strict).send("看看")
        let withheld = try #require(await other.requests.last?.messages.last?.content.first)
        #expect(withheld["is_error"] == true && inner(withheld).contains("用户没同意") && !inner(withheld).contains("a1"))
    }

    /// 请求按 Messages API：HTTPS、请求头、默认模型和 effort、工具的 input_schema；不发 thinking 和采样参数；
    /// 密钥只在 x-api-key 头里。模型可设置。
    /// 拒绝兜底：回复体顶层 model 是实际回答的模型；usage.iterations 里有 fallback_message 就是换过模型（粘滞的
    /// 后续请求没有 fallback 块，也认得出）。助手把实际回答的模型和换上的模型带在回复里；整条都拒了的不算换成功；
    /// fallback 块原样留在对话里。
    @Test func repliesSayWhichModelAnswered() async throws {
        let switched: JSONValue = ["type": "fallback", "from": ["model": "claude-opus-5-5"], "to": ["model": "claude-opus-4-8"]]
        func usage(_ kinds: [String]) -> JSONValue {
            ["input_tokens": 1, "output_tokens": 1, "iterations": .array(kinds.map { ["type": .string($0)] })]
        }
        let parsed = try ModelResponse(json: message([switched, ContentBlock.text("好")], stop: "end_turn",
                                                     extra: ["model": "claude-opus-4-8", "usage": usage(["message", "fallback_message"])]))
        #expect(parsed.model == "claude-opus-4-8" && parsed.fellBack && parsed.text == "好")
        let sticky = try ModelResponse(json: message([ContentBlock.text("好")], stop: "end_turn",
                                                     extra: ["model": "claude-opus-4-8", "usage": usage(["fallback_message"])]))
        #expect(sticky.fellBack)
        let plain = try ModelResponse(json: message([ContentBlock.text("好")], stop: "end_turn", extra: ["usage": usage(["message"])]))
        let bare = try ModelResponse(json: message([]))  // 没有 iterations
        #expect(plain.model == "claude-opus-5-5" && !plain.fellBack && !bare.fellBack)

        let rig = try await Rig(start: false)
        let model = ScriptedModel([
            ModelResponse(content: [switched, ContentBlock.toolUse(id: "u1", name: "read_project", input: [:])],
                          stopReason: "tool_use", model: "claude-opus-4-8", fellBack: true),
            ModelResponse(content: [ContentBlock.text("看完了")], stopReason: "end_turn", model: "claude-opus-4-8", fellBack: true),
            ModelResponse(content: [ContentBlock.text("好")], stopReason: "end_turn", model: "claude-opus-5-5"),
            ModelResponse(content: [], stopReason: "refusal", model: "claude-opus-4-8", fellBack: true),
        ])
        let assistant = Assistant(model: model, tools: rig.tools, consent: Gate(allow: all))
        let first = try await assistant.send("看看工程")
        #expect(first.model == "claude-opus-4-8" && first.fallbacks == ["claude-opus-4-8"] && first.text == "看完了")
        let echoed = try #require(await model.requests.last).messages[1].content
        #expect(echoed.first == switched && echoed.count == 2)
        let second = try await assistant.send("好")
        #expect(second.model == "claude-opus-5-5" && second.fallbacks.isEmpty)
        let refused = try await assistant.send("再来")
        #expect(refused.stopReason == "refusal" && refused.model == "claude-opus-4-8" && refused.fallbacks.isEmpty)
    }

    @Test func anthropicRequestFollowsTheMessagesAPI() async throws {
        let key = "sk-ant-fake-" + UUID().uuidString
        let replies = Replies([
            http(200, message([["type": "thinking", "thinking": "", "signature": "s"],
                               ["type": "tool_use", "id": "toolu_1", "name": "read_project", "input": [:]]])),
            http(200, message([], stop: "refusal", extra: ["stop_details": ["type": "refusal", "category": "bio"]])),
            http(200, message([["type": "text", "text": "好"]], stop: "end_turn")),
        ])
        var request = ModelRequest(system: "系统", messages: [ModelMessage(role: .user, content: [ContentBlock.text("你好")])],
                                   tools: [ModelTool(name: "read_project", description: "读", inputSchema: ["type": "object"])])
        let response = try await AnthropicClient(transport: ScriptedTransport(replies: replies), apiKey: { key }).send(request)
        #expect(response.toolUses.map(\.name) == ["read_project"] && response.content.count == 2)

        var config = AnthropicConfig()
        config.model = "claude-sonnet-5-5"
        config.effort = "low"
        config.fallbacks = false
        let refused = try await AnthropicClient(config: config, transport: ScriptedTransport(replies: replies),
                                                apiKey: { key }).send(request)
        #expect(refused.stopReason == "refusal" && refused.refusalCategory == "bio")
        request.effort = "xhigh"  // 助手定义里的 effort 盖过客户端的
        _ = try await AnthropicClient(config: config, transport: ScriptedTransport(replies: replies), apiKey: { key }).send(request)

        let sent = await replies.requests
        let first = sent[0]
        #expect(first.url?.absoluteString == "https://api.anthropic.com/v1/messages" && first.httpMethod == "POST")
        #expect(first.value(forHTTPHeaderField: "x-api-key") == key)
        #expect(first.value(forHTTPHeaderField: "anthropic-version") == "2026-10-21")
        #expect(first.value(forHTTPHeaderField: "anthropic-beta") == "server-side-fallback-2026-07-01")
        #expect(first.value(forHTTPHeaderField: "content-type") == "application/json")
        let bodyText = String(decoding: try #require(first.httpBody), as: UTF8.self)
        #expect(!bodyText.contains(key) && !(first.url?.absoluteString.contains(key) ?? true))
        let body = try JSONValue.parse(bodyText)
        #expect(body["model"] == "claude-opus-5-5" && body["max_tokens"] == 16000 && body["system"] == "系统")
        #expect(body["output_config"] == ["effort": "medium"] && body["fallbacks"] == "default")
        #expect(body["cache_control"] == ["type": "ephemeral"])
        #expect(body["messages"] == [["role": "user", "content": [["type": "text", "text": "你好"]]]])
        #expect(body["tools"] == [["name": "read_project", "description": "读", "input_schema": ["type": "object"]]])
        for absent in ["thinking", "temperature", "top_p", "top_k", "tool_choice"] { #expect(body[absent] == nil) }

        let second = try JSONValue.parse(try #require(sent[1].httpBody))
        #expect(second["model"] == "claude-sonnet-5-5" && second["output_config"] == ["effort": "low"])
        #expect(second["fallbacks"] == nil && sent[1].value(forHTTPHeaderField: "anthropic-beta") == nil)
        #expect(try JSONValue.parse(try #require(sent[2].httpBody))["output_config"] == ["effort": "xhigh"])
    }

    /// 密钥不出现在日志、错误文本、对话和工程库里；没有密钥、地址不是 HTTPS 时不发请求；超时、限流只当报错。
    @Test func keyNeverLeaksIntoLogsErrorsOrTheProject() async throws {
        let rig = try await Rig(start: false)
        let key = "sk-ant-fake-" + UUID().uuidString
        let echo = "invalid x-api-key: \(key)"
        let replies = Replies([
            http(200, message([ContentBlock.toolUse(id: "u1", name: "insert_clip", input: .object(insertArgs("c1")))])),
            http(200, message([ContentBlock.text("好了")], stop: "end_turn")),
            http(401, ["type": "error", "error": ["type": "authentication_error", "message": .string(echo)],
                       "request_id": "req_1"]),
            http(429, ["type": "error", "error": ["type": "rate_limit_error", "message": "slow down"]]),
            { (Data("<html>\(key)</html>".utf8), 200) },
            { throw TestError("connection reset, x-api-key=\(key)") },
            { throw URLError(.timedOut) },
        ])
        let log = LogSink()
        let client = AnthropicClient(transport: ScriptedTransport(replies: replies), apiKey: { key })
        let assistant = Assistant(model: client, tools: rig.tools, consent: Gate(allow: all), log: { log.add($0) })
        #expect(try await assistant.send("放一段").text == "好了")

        var errors: [ModelError] = []
        for _ in 0..<5 {
            do {
                _ = try await assistant.send("再来")
                Issue.record("应当报错")
            } catch let e as ModelError {
                errors.append(e)
            }
        }
        guard errors.count == 5, case .http(401, "authentication_error", let m, "req_1") = errors[0],
              case .http(429, "rate_limit_error", _, nil) = errors[1], case .badResponse = errors[2],
              case .transport = errors[3], case .transport(let timeout) = errors[4] else {
            Issue.record("错误类型不对：\(errors)")
            return
        }
        #expect(m.contains("invalid x-api-key") && timeout.contains("秒"))
        let texts = errors.map(\.description) + errors.compactMap(\.errorDescription) + [log.text]
        #expect(texts.allSatisfy { !$0.contains(key) })
        #expect(!(await assistant.history).map(\.json.text).joined().contains(key))
        let library = try [rig.dbPath, rig.dbPath + "-wal"].filter { FileManager.default.fileExists(atPath: $0) }
            .map { try Data(contentsOf: URL(fileURLWithPath: $0)) }
        #expect(!library.isEmpty && !library.contains { $0.range(of: Data(key.utf8)) != nil })

        // 失败那几次的用户消息接在同一条后面，没有两条用户消息挨着。
        let roles = await assistant.history.map(\.role)
        #expect(zip(roles, roles.dropFirst()).allSatisfy { $0 != $1 })

        // 没有密钥、地址不是 HTTPS：不发请求。
        let untouched = Replies([])
        let request = ModelRequest(system: "", messages: [], tools: [])
        await #expect(throws: ModelError.missingKey) {
            try await AnthropicClient(transport: ScriptedTransport(replies: untouched),
                                      apiKey: { throw TestError("钥匙串里没有") }).send(request)
        }
        var plain = AnthropicConfig()
        plain.endpoint = URL(string: "http://api.anthropic.com/v1/messages")!
        await #expect(throws: ModelError.insecureEndpoint("http://api.anthropic.com/v1/messages")) {
            try await AnthropicClient(config: plain, transport: ScriptedTransport(replies: untouched), apiKey: { key }).send(request)
        }
        #expect(await untouched.requests.isEmpty)
    }
}
