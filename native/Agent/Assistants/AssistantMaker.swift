// 自建助手的三种方式。每种都只出 `ProposedAssistant`（待用户确认），保存由 `AssistantLibrary.confirm` 做。
//
// 1. 从内置模板复制：不用模型，改个名字就是一份新定义。
// 2. 从一段描述生成：用 `Assistant` 循环（同一套模型客户端、同意、密钥），只给一个进程内的工具
//    submit_assistant；交来的定义当场过校验，不合格就把哪里不对回给模型，让它改了再交。不给工程工具，
//    数据范围上限为空：工程数据一点都不发。执行者 agent:助手库，同一时间只生成一份（执行者租约）。
// 3. 从一次会话存成：把那次会话里用户说过的话和用过的工具（只有名字，不带结果）整理成一段描述，走第 2 种。
//    同样不发工程数据。
import Foundation

public struct AssistantMaker: Sendable {
    private let model: any ModelClient
    private let tools: AgentTools
    private let consent: any ConsentGate
    private let registered: Set<String>
    private let log: @Sendable (String) -> Void

    public init(model: any ModelClient, tools: AgentTools, consent: any ConsentGate,
                log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.model = model
        self.tools = tools
        self.consent = consent
        registered = Set(tools.list().compactMap { $0["name"]?.stringValue })
        self.log = log
    }

    /// 从内置模板复制。名字不给就叫「<模板名>（副本）」。
    public func fromTemplate(_ id: String, name: String? = nil) throws -> ProposedAssistant {
        guard let template = BuiltinAssistants.all.first(where: { $0.id == id }) else {
            throw AssistantLibraryError.notFound(id)
        }
        var d = template
        d.id = ""
        d.name = name ?? template.name + "（副本）"
        return ProposedAssistant(definition: try d.validate(registered: registered), origin: .template(id),
                                 notes: ["复制自内置的「\(template.name)」"])
    }

    /// 从一段描述生成。
    public func fromDescription(_ text: String) async throws -> ProposedAssistant {
        try await generate("按下面这段描述写一个助手定义：\n\(text)", origin: .description, notes: [])
    }

    /// 从一次会话存成：只取用户说过的话和用过的工具名。
    public func fromSession(_ session: Assistant) async throws -> ProposedAssistant {
        let history = await session.history
        let said = history.filter { $0.role == .user }.flatMap(\.content)
            .compactMap { $0["type"] == "text" ? $0["text"]?.stringValue : nil }
        var used: [String] = []
        for m in history where m.role == .assistant {
            for b in m.content where b["type"] == "tool_use" {
                if let n = b["name"]?.stringValue, registered.contains(n), !used.contains(n) { used.append(n) }
            }
        }
        guard !said.isEmpty else { throw AssistantLibraryError.notGenerated("这次会话里用户还没说过话") }
        let granted = await session.granted.sorted().map(\.rawValue)
        let digest = """
            把下面这次会话的做法写成一个能反复用的助手定义。只根据这里写的内容，不要编。
            用户说过的话：
            \(said.map { "- " + $0 }.joined(separator: "\n"))
            用过的工具：\(used.isEmpty ? "无" : used.joined(separator: "、"))
            这次会话里用户同意发送的范围：\(granted.isEmpty ? "无" : granted.joined(separator: "、"))
            """
        return try await generate(digest, origin: .session,
                                  notes: ["来自一次会话：用户说了 \(said.count) 句，用过 \(used.count) 个工具"])
    }

    private func generate(_ prompt: String, origin: ProposedAssistant.Origin, notes: [String]) async throws
        -> ProposedAssistant {
        let box = Collected()
        let registered = self.registered
        var config = AssistantConfig()
        config.system = Self.system
        config.actor = "agent:助手库"
        config.name = "助手库"
        config.tools = []
        config.scopes = []
        config.maxRounds = 6
        config.localTools = [LocalTool(name: "submit_assistant", description: "交一份助手定义。不合格会说哪里不对，改了再交。",
                                       inputSchema: AssistantDefinition.schema(registered: registered)) { input in
            do {
                let d = try AssistantDefinition(json: input).validate(registered: registered)
                await box.set(d)
                return .ok(["accepted": true])
            } catch {
                return .failure("\(AgentTools.describe(error))。改了再交。")
            }
        }]
        let assistant = Assistant(model: model, tools: tools, consent: consent, config: config, log: log)
        _ = try await assistant.send(prompt)
        // 不能强制模型调工具（Opus 5.5 不收 tool_choice any/tool），没交就再提醒一次。
        if await box.value == nil { _ = try await assistant.send("请用 submit_assistant 把定义交上来。") }
        guard let d = await box.value else { throw AssistantLibraryError.notGenerated("模型没交出合格的定义") }
        return ProposedAssistant(definition: d, origin: origin, notes: notes)
    }

    static let system = """
        你帮用户写剪辑 Agent 应用里的助手定义。助手是一个角色：有名字、一句话简介、角色说明（它是谁、按什么标准取舍、\
        怎么做，会放进它的系统提示）、能用的工具、effort（想得多深：low、medium、high、xhigh、max）、最多能发给模型的\
        数据范围（project_structure 工程结构、media_paths 素材路径、frames 画面截图、transcripts 文字稿）。
        kind 为 editor 的按用户的话剪，改动进草稿、交建议；为 reviewer 的只读，逐条出评审意见，每条意见能试做；\
        为 planner 的只读、不改工程，在编剧和分镜链里出稿子、镜头表、缺口清单，只能选读取工具。
        工具只能从 submit_assistant 参数里列的那些选，只选用得上的；评审至少要有读工程的工具，想让意见能试做还要\
        有改时间线的命令。范围只选用得上的。
        用 submit_assistant 交定义；不合格会告诉你哪里不对，改了再交。交成功后用一句话说你写了什么。
        """
}

/// 进程内工具交来的结果。
actor Collected {
    private(set) var value: AssistantDefinition?
    func set(_ v: AssistantDefinition) { value = v }
}
