// 评审模式：评审只读、逐条出意见（当场核对）；每条意见试做成一个自己的草稿，执行者 agent:<助手名>·评审，
// 用户可以分别采用；意见和草稿能互查；评审时同意过的范围试做时不再问；数据范围上限之外的不问、不发。
import Agent
import Foundation
import Kernel
import Testing

@Suite struct ReviewTests {
    func comment(_ id: String, at: Ticks, _ suggestion: String, confidence: String = "high") -> JSONValue {
        ContentBlock.toolUse(id: id, name: "add_review_comment", input: [
            "at": .int(at), "observation": "这里有问题", "rule": "画面轨不留空档", "confidence": .string(confidence),
            "suggestion": .string(suggestion)])
    }

    func use(_ id: String, _ name: String, _ input: JSONValue) -> JSONValue {
        ContentBlock.toolUse(id: id, name: name, input: input)
    }

    func done(_ text: String = "好") -> ModelResponse { ModelResponse(content: [ContentBlock.text(text)], stopReason: "end_turn") }

    @Test func commentsAreTriedOneDraftEach() async throws {
        let rig = try await Rig(start: false)
        for args in [insertArgs("c1", length: 4 * second), insertArgs("c2", start: 6 * second)] {
            _ = try await rig.endpoint.perform(name: "insert_clip", params: JSONValue.object(args).data, actor: "user")
        }
        var qc = try #require(BuiltinAssistants.all.first { $0.id == "builtin.qc" })
        qc.tools.append("propose")  // 定义里有 propose，试做时也要拿掉
        let model = ScriptedModel([
            ModelResponse(content: [use("r1", "read_project", [:]), comment("r2", at: 0, "x", confidence: "very")],
                          stopReason: "tool_use"),
            ModelResponse(content: [comment("r3", at: 4 * second, "把 c2 挪到 4 秒"), comment("r4", at: 0, "c1 从 2 秒切开，删后半段"),
                                    comment("r5", at: 0, "开头再快一点", confidence: "low")], stopReason: "tool_use"),
            done("三处问题"),
        ])
        let gate = Gate(allow: Set(DataScope.allCases))
        let board = try ReviewBoard(reviewer: qc, model: model, tools: rig.tools, consent: gate)
        #expect(board.actor == "agent:builtin.qc·评审")  // 按 id，不按名字
        let found = try await board.review()
        #expect(found.map(\.id) == ["c1", "c2", "c3"] && found.map(\.confidence) == [.high, .high, .low])
        var requests = await model.requests
        #expect(Set(requests[0].tools.map(\.name)) == ["read_project", "read_frame", "add_review_comment"])
        #expect(requests[0].effort == "low")
        let first = try #require(requests[1].messages.last?.content)
        #expect(!inner(first[0]).contains("/片/a1.mov"))  // 素材路径不在质检的上限里：不问、不发
        #expect(first[1]["is_error"] == true && inner(first[1]).contains("confidence"))
        #expect(await rig.endpoint.liveDrafts().isEmpty)
        #expect(try rig.journalCount() == 3)  // 评审只读

        // 试做 c1：模型想提交被拦（工具里没有 propose），改完由评审板提交。
        await model.append([ModelResponse(content: [use("t1", "propose", ["title": "x"]),
                                                    use("t2", "move_clip", ["clip": "c2", "track": "v1", "start": .int(4 * second)])],
                                          stopReason: "tool_use"), done()])
        guard case .pending(let d1) = try await board.trial("c1") else { Issue.record("应当待采用"); return }
        requests = await model.requests
        let trialTools = Set(requests[3].tools.map(\.name))
        #expect(trialTools.contains("move_clip") && !trialTools.contains("propose") && !trialTools.contains("add_review_comment"))
        #expect(requests[4].messages.last?.content.first.map(inner)?.contains("不能用 propose") == true)
        // 试做 c2：另一个草稿。
        await model.append([ModelResponse(content: [
            use("t3", "split_clip", ["clip": "c1", "at": .int(2 * second), "newID": "c1b"]),
            use("t4", "delete_clip", ["clip": "c1b", "ripple": false])], stopReason: "tool_use"), done()])
        guard case .pending(let d2) = try await board.trial("c2") else { Issue.record("应当待采用"); return }
        #expect(d1 != d2)
        let drafts = await rig.endpoint.liveDrafts()
        #expect(drafts.map(\.actor) == ["agent:builtin.qc·评审", "agent:builtin.qc·评审"])
        #expect(drafts.map(\.title) == ["试做 c1：把 c2 挪到 4 秒（依据：画面轨不留空档）",
                                         "试做 c2：c1 从 2 秒切开，删后半段（依据：画面轨不留空档）"])
        await #expect(throws: ReviewError.alreadyTried("c1", draft: d1)) { try await board.trial("c1") }

        // 意见和草稿互查；用户分别采用；忽略的单独标。
        #expect(await board.comment(forDraft: d2)?.id == "c2")
        #expect(await board.comments.map(\.draft) == [d1, d2, nil])
        let touched = await board.touched(by: DraftReread(drafts: [d2, 99])), all = await board.touched(by: DraftReread(all: true))
        #expect(touched == ["c2"] && all == ["c1", "c2"])  // 草稿事件之后要重取状态的：没试做的 c3 不用
        _ = try await rig.endpoint.adoptDraft(d2, actor: "user")
        try await board.ignore("c3")
        #expect(try await board.state(of: "c1") == .tried(draft: d1, status: .pending, stale: false))
        #expect(try await board.state(of: "c2") == .tried(draft: d2, status: .adopted, stale: false))
        #expect(try await board.state(of: "c3") == .ignored)
        #expect(await gate.asked == [[.projectStructure]])  // 试做时不再问

        // 试做没改动：报错，不留草稿。存下来的意见能恢复。
        await model.append([done("不用改")])
        await #expect(throws: ReviewError.noChange("不用改")) { try await board.trial("c3") }
        #expect(await rig.endpoint.openDraft(of: board.actor) == nil)
        // 上次试做出错留下的草稿：再试时先丢掉，不混进新的建议。
        let moveC2: (String, Ticks) -> ModelResponse = { id, at in
            ModelResponse(content: [use(id, "move_clip", ["clip": "c2", "track": "v1", "start": .int(at)])], stopReason: "tool_use")
        }
        await model.append([moveC2("t5", 5 * second)])
        await #expect(throws: (any Error).self) { try await board.trial("c3") }
        let leftover = try #require(await rig.endpoint.openDraft(of: board.actor))
        await model.append([moveC2("t6", 3 * second), done()])
        guard case .pending(let d3) = try await board.trial("c3") else { Issue.record("应当待采用"); return }
        #expect(try await rig.endpoint.draft(leftover)?.status == .discarded)
        #expect(try await rig.endpoint.draft(d3)?.steps.count == 1)
        let restored = try ReviewBoard(record: await board.record(), model: model, tools: rig.tools, consent: gate)
        let before = await board.comments
        #expect(await restored.comments == before)
        #expect(await restored.comment(forDraft: d1)?.id == "c1")
        #expect(throws: ReviewError.notReviewer("通用剪辑")) {
            try ReviewBoard(reviewer: BuiltinAssistants.all[0], model: model, tools: rig.tools, consent: gate)
        }
        qc.id = ""
        #expect(throws: ReviewError.unsaved("技术质检")) {
            try ReviewBoard(reviewer: qc, model: model, tools: rig.tools, consent: gate)
        }
    }

    /// 角色助手按定义跑：执行者 agent:<名字>，只看得到白名单里的工具，调白名单外的回错误。
    @Test func definitionConfiguresTheLoop() async throws {
        let rig = try await Rig(start: false)
        let def = AssistantDefinition(id: "a-1", name: "只放片段", kind: .editor, summary: "", instructions: "只放片段。",
                                      tools: ["read_project", "insert_clip", "propose"], effort: "high")
        let model = ScriptedModel([ModelResponse(content: [use("u1", "insert_clip", .object(insertArgs("c1"))),
                                                           use("u2", "delete_clip", ["clip": "c1", "ripple": false])],
                                                 stopReason: "tool_use"), done()])
        let assistant = Assistant(model: model, tools: rig.tools, consent: Gate(allow: Set(DataScope.allCases)),
                                  config: AssistantConfig(definition: def))
        let reply = try await assistant.send("放一段")
        #expect(reply.toolCalls.map(\.isError) == [false, true])
        let request = try #require(await model.requests.first)
        #expect(Set(request.tools.map(\.name)) == ["read_project", "insert_clip", "propose"] && request.effort == "high")
        #expect(request.system.hasPrefix("你是「只放片段」。只放片段。"))
        #expect(await rig.endpoint.liveDrafts().map(\.actor) == ["agent:a-1"])
        var raw = AssistantConfig()
        raw.actor = "user"  // 执行者一律 agent: 开头
        #expect(Assistant(model: model, tools: rig.tools, consent: Gate(allow: []), config: raw).actor == "agent:user")

        // 进程内工具的结果是这边生成的，不含工程数据：不问同意、不扣。
        raw.localTools = [LocalTool(name: "note", description: "", inputSchema: ["type": "object"]) { _ in .ok(["ok": true]) }]
        let gate = Gate(allow: [])
        let noted = try await Assistant(model: ScriptedModel([ModelResponse(content: [use("n1", "note", [:])], stopReason: "tool_use"),
                                                              done()]), tools: rig.tools, consent: gate, config: raw).send("记一下")
        #expect(noted.toolCalls.map(\.withheld) == [[]] && noted.toolCalls.map(\.isError) == [false])
        #expect(await gate.asked.isEmpty)
    }

    /// 同一个评审助手开两块板：一块在评审时，另一块评审、试做都报「正在忙」，同一执行者的会话也一样；
    /// 前一块做完（租约放掉）后，另一块能用。出错时也放掉。
    @Test func oneReviewerRunsOneBoardAtATime() async throws {
        let rig = try await Rig(start: false)
        let qc = try #require(BuiltinAssistants.all.first { $0.id == "builtin.qc" })
        let all = Gate(allow: Set(DataScope.allCases))
        let held = HeldModel()
        let first = try ReviewBoard(reviewer: qc, model: held, tools: rig.tools, consent: all)
        let second = try ReviewBoard(reviewer: qc, model: ScriptedModel([done("没问题")]), tools: rig.tools, consent: all)
        let running = Task { try await first.review() }
        while await !held.waiting { await Task.yield() }
        let busy = AssistantError.actorBusy("技术质检")
        #expect(busy.description == "这个助手正在忙：技术质检")
        await #expect(throws: busy) { try await second.review() }
        var same = AssistantConfig(definition: qc)
        same.actor = second.actor
        await #expect(throws: busy) {
            try await Assistant(model: ScriptedModel([]), tools: rig.tools, consent: all, config: same).send("看看")
        }
        await held.release()
        #expect(try await running.value.isEmpty)
        #expect(try await second.review().isEmpty)
        await #expect(throws: (any Error).self) { try await second.review() }  // 脚本用完了：出错
        #expect(!rig.tools.leases.isHeld(second.actor))
    }

    /// 试做从丢残留草稿到提交建议整段拿着租约，不只是请求模型那一段（不然别的板会插进同一个草稿）。
    @Test func trialHoldsTheLeaseThroughProposal() async throws {
        let rig = try await Rig(start: false)
        let probe = ProbeEndpoint(engine: rig.endpoint)
        let tools = AgentTools(endpoint: probe)
        let seen = Calls()
        probe.watch { call in  // 丢草稿、提交时记下那个执行者的租约拿没拿着
            let parts = call.split(separator: " ", maxSplits: 1).map(String.init)
            guard ["propose", "discard"].contains(parts[0]) else { return }
            seen.add(parts[0] + (tools.leases.isHeld(parts[1]) ? " 拿着" : " 没拿"))
        }
        let qc = try #require(BuiltinAssistants.all.first { $0.id == "builtin.qc" })
        let model = ScriptedModel([ModelResponse(content: [comment("r1", at: 0, "放一段")], stopReason: "tool_use"), done(),
                                   ModelResponse(content: [use("t1", "insert_clip", .object(insertArgs("c1")))],
                                                 stopReason: "tool_use")])
        let board = try ReviewBoard(reviewer: qc, model: model, tools: tools, consent: Gate(allow: Set(DataScope.allCases)))
        _ = try await board.review()
        await #expect(throws: (any Error).self) { try await board.trial("c1") }  // 改了一步后出错，留下草稿
        await model.append([ModelResponse(content: [use("t2", "insert_clip", .object(insertArgs("c2")))],
                                          stopReason: "tool_use"), done()])
        guard case .pending = try await board.trial("c1") else { Issue.record("应当待采用"); return }
        #expect(seen.list == ["discard 拿着", "propose 拿着"])
    }
}

/// 第一次请求停住，等 `release()` 再回「好」：让一块评审板停在半路。
actor HeldModel: ModelClient {
    private var parked: CheckedContinuation<Void, Never>?
    private(set) var waiting = false

    func send(_ request: ModelRequest) async throws -> ModelResponse {
        if parked == nil, !waiting {
            await withCheckedContinuation { parked = $0; waiting = true }
        }
        return ModelResponse(content: [ContentBlock.text("好")], stopReason: "end_turn")
    }

    func release() {
        parked?.resume()
        parked = nil
    }
}
