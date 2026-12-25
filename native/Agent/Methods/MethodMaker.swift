import Foundation

/// 生成定义时只发用户说过的话和调用过的工具名。
enum MethodMaker {
    static func draft(said: [String], used: Set<String>, model: any ModelClient, tools: AgentTools,
                      consent: any ConsentGate) async throws -> MethodDefinition {
        guard !said.isEmpty else { throw MethodError("session", "会话里还没有用户消息") }
        let registered = Set(tools.list().compactMap { $0["name"]?.stringValue })
        let box = MethodSubmission()
        var config = AssistantConfig()
        config.system = """
            把这段会话提炼成可复用的剪辑方法。只用给出的资料，别编工程细节、作者和许可。
            用 submit_method 交方法，正文可用 SKILL.md 的格式。不给本机路径、书签或账户名。
            formatVersion 写 1，id 用英文短名，source.version 写 1，未知来源字段留空。
            工具和发送范围都只选必要的。参数是可填写的名字和说明。交成功后用一句话总结。
            """
        config.actor = "agent:方法库"
        config.tools = []
        config.scopes = []
        config.maxRounds = 6
        config.localTools = [LocalTool(name: "submit_method", description: "提交方法定义，当场校验",
                                      inputSchema: MethodDefinition.schema(registered)) { input in
            do {
                let method = try MethodDefinition.decode(input, registered: registered)
                await box.accept(method)
                return .ok(["accepted": true])
            } catch { return .failure(AgentTools.describe(error)) }
        }]
        let assistant = Assistant(model: model, tools: tools, consent: consent, config: config)
        _ = try await assistant.send("用户说过的话：\n" + said.joined(separator: "\n") + "\n用过的工具：" + used.sorted().joined(separator: "、"))
        guard let method = await box.method else { throw MethodError("submit_method", "模型没交出合格的方法") }
        return method
    }
}

private actor MethodSubmission {
    private(set) var method: MethodDefinition?
    func accept(_ method: MethodDefinition) { self.method = method }
}
