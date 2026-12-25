// 应用内助手：用户在应用里打一句话，助手把对话和工具清单发给模型；模型要调工具，就在进程内直接调
// `AgentTools`（不走 MCP），执行者默认是 `agent:assistant`——和外接 Agent 一样只进自己的草稿、提交建议，
// 采用只能由用户在界面上做（内核兜底）。助手库（Assistants/）里的角色助手、评审、生成定义都用这同一个循环，
// 只是配置不同：执行者（一律 agent: 开头）、能用的工具、最多能发的数据范围、effort、进程内的额外工具。
//
// - 对话只往后加：模型回的内容块原样放回（thinking 块和签名不改不删），系统提示和工具清单整个会话不变。
//   模型要求这样，改了前面的内容，它之前的推理会作废。
// - 工具结果放进对话前先过同意（Consent.swift）：本次会话没同意过的范围先问界面；这条消息里拒绝过的不再问，
//   下一条消息再问。
// - 模型请求失败（网络、超时、限流、密钥不对）原样抛给界面，不自动重试；对话停在发出去的那一步，
//   用户再发一句就接着来。正确性不靠超时（不变量第 6 条）：工具都是落盘后才返回的，超时只是这次没回答。
// - 开了拒绝兜底（AnthropicClient）时，原模型被误拒会由服务端换模型重跑。回复里带上实际回答的模型和这条消息里
//   换过的模型，界面照实显示（换上的模型按它自己的价格计费）。
// - 日志只记步骤（第几次请求、调了哪个工具、成没成、问了哪些同意），不记工具参数、结果和密钥。
// - 一条消息从头到尾拿着执行者租约（Lease.swift）：同一个执行者的另一个会话这时发消息，报「正在忙」。
import Foundation
import Kernel

public struct AssistantConfig: Sendable {
    public var system = Assistant.defaultSystem
    /// 一条用户消息里最多请求模型几次（模型每要一轮工具算一次），防止停不下来。
    public var maxRounds = 40
    /// 执行者；不是 agent: 开头的会补上（草稿按它挂，内核不让 agent: 采用）。
    public var actor = Assistant.actorName
    /// 显示名：执行者正忙时报给用户。
    public var name = "助手"
    /// 能用的 `AgentTools` 工具；nil 是全部。不在里面的不给模型看，调了也回错误。
    public var tools: Set<String>?
    /// 最多能发给模型的数据范围：不在里面的不问用户，直接不发（权限上限）。
    public var scopes = Set(DataScope.allCases)
    /// 一开始就算同意过的范围（比如评审时同意过、接着试做），不再问。
    public var granted: Set<DataScope> = []
    /// 覆盖模型客户端的 effort；nil 用客户端的。
    public var effort: String?
    /// 进程内的额外工具（交评审意见、交助手定义）：结果是这边生成的，不含工程数据，不过同意。
    public var localTools: [LocalTool] = []
    var methodTitleSuffix: String?
    /// 外面已经替这个执行者拿着租约（评审板一次试做从头到尾拿着）：循环里不再拿。只在模块里设。
    var lease: ActorLease?
    var comparison: TeamProjection?

    public init() {}
}

/// 进程内的额外工具：模型调它时直接跑 `run`，不经 `AgentTools`。
public struct LocalTool: Sendable {
    public var tool: ModelTool
    public var run: @Sendable (JSONValue) async -> ToolResult

    public init(name: String, description: String, inputSchema: JSONValue,
                run: @escaping @Sendable (JSONValue) async -> ToolResult) {
        tool = ModelTool(name: name, description: description, inputSchema: inputSchema)
        self.run = run
    }
}

public struct AssistantReply: Sendable, Equatable {
    public struct ToolCall: Sendable, Equatable {
        public var name: String
        public var isError: Bool
        /// 这次结果里用户没同意、没发给模型的范围。
        public var withheld: [DataScope]
    }

    /// 模型最后一条消息里的文字。
    public var text: String
    /// end_turn、max_tokens、refusal（`refusalCategory` 给类别），或 max_rounds（来回次数到了上限）。
    public var stopReason: String
    public var refusalCategory: String?
    public var toolCalls: [ToolCall]
    /// 最后一次回复实际是哪个模型写的；模型客户端没给就是 nil。
    public var model: String? = nil
    /// 这条消息里原模型被拒、换模型重跑以后由谁回答的，按先后、不重复；空表示没换过。整条兜底都拒了的不算。
    public var fallbacks: [String] = []
}

public enum AssistantError: Error, Equatable, CustomStringConvertible, LocalizedError {
    /// 上一条消息还没处理完。
    case busy
    /// 同一个执行者正在别处跑（另一个会话、另一块评审板）；带助手名。
    case actorBusy(String)

    public var description: String {
        switch self {
        case .busy: return "助手还在处理上一条消息，等它说完再发"
        case .actorBusy(let name): return "这个助手正在忙：\(name)"
        }
    }

    public var errorDescription: String? { description }
}

public actor Assistant {
    public enum Progress: Sendable {
        case running(String), finished(AssistantReply.ToolCall), fallback(String)
    }

    public static let actorName = "agent:assistant"

    public static let defaultSystem = """
        你是剪辑 Agent 应用里的剪辑助手，和用户一起剪当前打开的这个工程，用工具读工程、改时间线。
        - 你的改动先进你自己的草稿，不直接改工程。一组改动做完调 propose，title 用一句话说这组改动做了什么；\
        用户在界面上采用后才进工程（工程开了自动采用时提交就采用）。你不能自己采用。
        - 动手前先 read_project。时间都是整数 flick，1 秒 = \(TimeBase.perSecond) flick。新片段的 id 由你起，不能重复。
        - 工具报错时草稿和工程都没有改动，看说明改了参数再调。propose 报冲突时先 rebase_draft，还冲突就 \
        discard_draft、重读、重来。undo、redo 只管你的草稿。
        - 一份草稿最多 \(StoreOptions.draftMaxSteps) 步。命令报「这份草稿已经 N 步，先交上去再开新的」时，先 propose \
        交上这一份，再接着发命令，会开一份新草稿；新草稿不含还没采用的那份，要用到那份里新起的片段，等用户采用了再做。
        - read_frame 和 read_project 一样默认看你的草稿，source 填 project 看工程；export_video 只导已采用的部分。
        - 用户要剪口播并导出时，先 transcribe 等转写完成，再 read_transcript，按 cut_before（词数组第 6 项）选能落刀的段，调用 delete_words。\
        如实告诉用户哪些段删不了。删完用 propose 提交，再用 await_review 等这份建议。只有已采用才调用 export_video。\
        已丢弃或过期就告诉用户，不自行重交；还没定就告诉用户仍待审。如果这次口播的 propose 直接报冲突，也告诉用户并停下。
        - 工程数据发给你要用户同意。工具结果里写着用户没同意的部分不会给你：不要反复要，换别的办法，或直接问用户。
        - 用用户的语言回答，简短说清做了什么、提交了什么、还要用户做什么。
        """

    private let model: any ModelClient
    private let tools: AgentTools
    private let consent: any ConsentGate
    private let config: AssistantConfig
    private let log: @Sendable (String) -> Void
    private let toolList: [ModelTool]
    private let local: [String: LocalTool]
    private var busy = false
    private var usedTools: Set<String> = []
    private(set) var usage = TeamUsage()
    /// 执行者（agent: 开头）。
    public nonisolated let actor: String

    /// 到现在为止发给模型的对话（只往后加）。
    public private(set) var history: [ModelMessage] = []
    /// 本次会话用户同意过的范围。
    public private(set) var granted: Set<DataScope> = []

    public init(model: any ModelClient, tools: AgentTools, consent: any ConsentGate, config: AssistantConfig = AssistantConfig(),
                log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.model = model
        self.tools = tools
        self.consent = consent
        self.config = config
        self.log = log
        actor = config.actor.hasPrefix("agent:") ? config.actor : "agent:" + config.actor
        granted = config.granted.intersection(config.scopes)
        local = Dictionary(config.localTools.map { ($0.tool.name, $0) }) { a, _ in a }
        toolList = config.comparison?.toolList ?? (tools.list().compactMap { t in
            guard let name = t["name"]?.stringValue, config.tools?.contains(name) ?? true,
                  config.localTools.allSatisfy({ $0.tool.name != name }) else { return nil }
            return ModelTool(name: name, description: t["description"]?.stringValue ?? "",
                             inputSchema: t["inputSchema"] ?? ["type": "object"])
        } + config.localTools.map(\.tool))
    }

    public func draftMethod() async throws -> MethodDefinition {
        let said = history.filter { $0.role == .user }.flatMap(\.content)
            .compactMap { $0["type"] == "text" ? $0["text"]?.stringValue : nil }
        return try await MethodMaker.draft(said: said, used: usedTools, model: model, tools: tools, consent: consent)
    }

    /// 发一条用户消息，一直跑到模型不再要工具，回它最后说的话。
    public func send(_ text: String,
                     progress: @Sendable (Progress) async -> Void = { _ in }) async throws -> AssistantReply {
        try Task.checkCancellation()
        guard !busy else { throw AssistantError.busy }
        let lease = config.lease?.holds(actor, in: tools.leases) == true
            ? nil : try tools.leases.acquire(actor, name: config.name)
        defer { lease?.release() }
        busy = true
        defer { busy = false }
        usage = TeamUsage()
        appendUser([ContentBlock.text(text)])
        var denied: Set<DataScope> = []
        var calls: [AssistantReply.ToolCall] = []
        var served: String?
        var fallbacks: [String] = []
        func reply(_ text: String, _ stop: String, _ category: String? = nil) -> AssistantReply {
            AssistantReply(text: text, stopReason: stop, refusalCategory: category, toolCalls: calls, model: served,
                           fallbacks: fallbacks)
        }
        for round in 1...max(config.maxRounds, 1) {
            try Task.checkCancellation()
            log("第 \(round) 次请求模型，对话 \(history.count) 条")
            let response: ModelResponse
            do {
                try Task.checkCancellation()
                usage.modelRequests += 1
                response = try await model.send(ModelRequest(system: config.system, messages: history, tools: toolList,
                                                             effort: config.effort))
            } catch {
                try Task.checkCancellation()
                log("模型请求失败：\(AgentTools.original(error))")
                throw error
            }
            try Task.checkCancellation()
            served = response.model ?? served
            let byFallback = response.fellBack && response.stopReason != "refusal"
            if byFallback, let m = response.model, !fallbacks.contains(m) {
                fallbacks.append(m)
                await progress(.fallback(m))
            }
            log("模型回复：\(response.stopReason)，\(response.content.count) 块，要调 \(response.toolUses.count) 个工具"
                + (byFallback ? "（原模型拒绝，换 \(response.model ?? "兜底模型") 回答）" : ""))
            let uses = response.toolUses
            if config.comparison != nil, uses.count > Team.maxToolsPerRound {
                return reply("", "max_tools")
            }
            // 拒绝的回复不算数；写到一半被截断的工具调用跑不了。这两种都不放进对话，对话停在上一步。
            if response.stopReason == "refusal" || (response.stopReason == "max_tokens" && !uses.isEmpty) {
                return reply(response.text, response.stopReason, response.refusalCategory)
            }
            let message = ModelMessage(role: .assistant, content: response.content)
            if response.stopReason == "pause_turn" {
                history.append(message)
                continue
            }
            guard !uses.isEmpty else {
                history.append(message)
                return reply(response.text, response.stopReason)
            }
            let results = try await runTools(uses, denied: &denied, calls: &calls, progress: progress)
            try Task.checkCancellation()
            history += [message, ModelMessage(role: .user, content: results)]
        }
        log("一条消息里请求了 \(config.maxRounds) 次模型，先停下")
        return reply("", "max_rounds")
    }

    /// 上一次没回完（出错）时对话停在用户这边：新的话接在那条用户消息后面，不另起一条。
    private func appendUser(_ blocks: [JSONValue]) {
        if let last = history.last, last.role == .user {
            history[history.count - 1].content += blocks
        } else {
            history.append(ModelMessage(role: .user, content: blocks))
        }
    }

    private func runTools(_ uses: [(id: String, name: String, input: JSONValue)], denied: inout Set<DataScope>,
                          calls: inout [AssistantReply.ToolCall],
                          progress: @Sendable (Progress) async -> Void) async throws -> [JSONValue] {
        var results: [(id: String, name: String, result: ToolResult, local: Bool)] = []
        for use in uses {
            try Task.checkCancellation()
            await progress(.running(use.name))
            try Task.checkCancellation()
            let r: ToolResult
            usage.toolCalls += 1
            if let projection = config.comparison {
                r = try await projection.call(use.name, input: use.input, key: use.id, actor: actor)
            } else if let tool = local[use.name] {
                r = await tool.run(use.input)
            } else if config.tools?.contains(use.name) == false {
                r = .failure("这个助手不能用 \(use.name)")
            } else {
                var args = use.input.objectValue ?? [:]
                if use.name == "propose", let title = args["title"]?.stringValue, !title.isEmpty,
                   let suffix = config.methodTitleSuffix {
                    args["title"] = .string(title.hasSuffix(suffix) ? title : title + suffix)
                }
                if let result = await tools.call(use.name, arguments: args, actor: actor, requestKey: use.id) {
                    usedTools.insert(use.name)
                    r = result
                } else { r = .failure("没有叫 \(use.name) 的工具") }
            }
            log("工具 \(use.name)：\(r.isError ? "出错" : "成功")")
            results.append((use.id, use.name, r, local[use.name] != nil))
        }
        try Task.checkCancellation()
        let known = config.comparison != nil || granted.contains(.mediaPaths) ? [] : await knownPaths()
        try Task.checkCancellation()
        let scopes = results.map { $0.local ? [] : Outbound.scopes(of: $0.result, tool: $0.name, knownPaths: known) }
        let ask = scopes.reduce(into: Set<DataScope>()) { $0.formUnion($1) }.subtracting(granted).subtracting(denied)
            .intersection(config.scopes)
        if !ask.isEmpty {
            let ok = await consent.request(ask).intersection(ask)
            try Task.checkCancellation()
            granted.formUnion(ok)
            denied.formUnion(ask.subtracting(ok))
            log("问同意：\(Self.titles(ask))；同意了：\(Self.titles(ok))")
        }
        var blocks: [JSONValue] = []
        for (i, r) in results.enumerated() {
            blocks.append(Outbound.toolResult(id: r.id, r.result, tool: r.name,
                                              allowed: r.local ? Set(DataScope.allCases) : granted,
                                              knownPaths: r.local ? [] : known))
            let call = AssistantReply.ToolCall(name: r.name, isError: r.result.isError, withheld: scopes[i].subtracting(granted).sorted())
            calls.append(call)
            await progress(.finished(call))
        }
        return blocks
    }

    /// 工程和助手自己的草稿里登记过的素材路径，长的在前（换的时候先换长的）。
    private func knownPaths() async -> [String] {
        var docs = [await tools.endpoint.currentState().document]
        for d in await tools.endpoint.liveDrafts() where d.actor == actor {
            if let doc = d.document { docs.append(doc) }
        }
        let paths = Set(docs.flatMap { $0.assets.values.map(\.path) }.filter { !$0.isEmpty })
        return paths.sorted { $0.count != $1.count ? $0.count > $1.count : $0 < $1 }
    }

    private static func titles(_ s: Set<DataScope>) -> String {
        s.isEmpty ? "无" : s.sorted().map(\.title).joined(separator: "、")
    }
}
