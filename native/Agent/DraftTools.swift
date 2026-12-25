// 编辑会话的工具：提交建议、读草稿、rebase、丢弃（STATE 第 21 条）。命令工具和导入把改动放进调用者自己的
// 草稿；这里把草稿交给用户审。采用只有用户能做（界面上点，或工程开了自动采用），Agent 的工具清单里没有
// 「采用」和「开关自动采用」，内核也拦着 `agent:` 执行者。
import Foundation
import Kernel

enum DraftTools {
    static let draftProperty: JSONValue = ["type": "integer", "minimum": 1]

    /// 草稿到了步数上限（内核 `KernelError.draftFull`）时补在错误后面的话，命令工具和 import_media 用。
    static let whenFull = "先调 propose 交上这一份，再发命令就开新草稿接着改；新草稿不含还没采用的这一份，要用到它里面"
        + "新起的片段，等用户采用了再做。没有 propose 的（组队的一版、试做）就停在这里，应用会替你交。"

    static let propose = BuiltinTool(
        name: "propose", title: "提交建议",
        description: "把你的草稿提交成一条建议，等用户在界面上采用；工程开了自动采用时提交就采用。title 用一句话说"
            + "这组改动做了什么，用户审的时候看。status 为 pending：需要接着做时，用 await_review 等采用；"
            + "adopted：已并进工程，seq 是那一步的日志序号；conflicts：和基线之后别人的改动冲突，草稿过期，先"
            + " rebase_draft，还冲突就 discard_draft 重来。提交后再发命令会开一份新草稿，基于那时的工程，不含还没"
            + "采用的这条建议。一份草稿最多 \(StoreOptions.draftMaxSteps) 步，到了再发命令会报「这份草稿已经 N 步，"
            + "先交上去再开新的」，草稿不变：先 propose 交上这一份，再接着改。",
        schema: ToolArguments.withRequestKey(BuiltinTool.schema(["title": ["type": "string", "minLength": 1]],
                                                                 required: ["title"])),
        readOnly: false
    ) { tools, args, actor in
        let review = try tools.draftReview()
        let receipt = try await review.endpoint.propose(actor: actor, title: args.string("title"), requestKey: args.requestKey())
        let result = outcome(receipt)
        if let id = result.structured?["draft"]?.intValue, result.structured?["status"] != "conflicts" {
            review.remember(id, actor: actor)
        }
        return result
    }

    static let awaitReview = BuiltinTool(
        name: "await_review", title: "等待审阅",
        description: "propose 后需要等用户采用才能继续时调用。draft 省略时等当前打开的作品里你最近提交的建议。"
            + "adopted（已采用，带 seq）可以继续 export_video；discarded（已丢弃）或 stale（过期，需要 rebase）"
            + "就告诉用户，不要自行重交。pending（还没定）就告诉用户仍待审；cancelled（已取消）就停下。",
        schema: BuiltinTool.schema(["draft": draftProperty,
                                    "max_wait_seconds": ["type": "integer", "minimum": 1, "maximum": 600, "default": 600]]),
        readOnly: true
    ) { tools, args, actor in
        let id = try args.optionalInt("draft", in: 1...Int64.max)
        let seconds = try args.int("max_wait_seconds", default: 600, in: 1...600)
        return try await tools.draftReview().wait(draft: id, actor: actor, timeout: .seconds(seconds))
    }

    static let readDraft = BuiltinTool(
        name: "read_draft", title: "读草稿",
        description: "不给 draft：列出你打开的草稿和待审的建议。给 draft（id）：读那一份，已采用的带 adoptedSeq"
            + "（那一步的日志序号）。每份带状态、标题、基线、各步（命令和参数）、冲突；时间线内容用 read_project 看。",
        schema: BuiltinTool.schema(["draft": draftProperty]), readOnly: true
    ) { tools, args, actor in
        if let id = try args.optionalInt("draft", in: 1...Int64.max) {
            guard let view = try await tools.endpoint.draft(id) else { return .failure("没有草稿 \(id)") }
            return .ok(draftJSON(view))
        }
        let mine = await tools.endpoint.liveDrafts().filter { $0.actor == actor }
        return .ok(["drafts": .array(mine.map(draftJSON))])
    }

    static let rebaseDraft = BuiltinTool(
        name: "rebase_draft", title: "把草稿挪到最新",
        description: "把草稿挪到当前工程上：在最新的工程上重跑各步，没冲突就把基线挪到最新，草稿里就有了别人这期间"
            + "的改动；有冲突就列出来，草稿还是过期的，只能 discard_draft 重来。不给 draft 就是你打开的草稿。",
        schema: BuiltinTool.schema(["draft": draftProperty]), readOnly: false
    ) { tools, args, actor in
        let id = try await target(tools, args, actor)
        let conflicts = try await tools.endpoint.rebaseDraft(id, actor: actor)
        guard conflicts.isEmpty else {
            return .ok(["draft": .int(id), "rebased": false, "conflicts": .array(conflicts.map(conflictJSON))])
        }
        let baseline = try await tools.endpoint.draft(id)?.baseline ?? 0
        return .ok(["draft": .int(id), "rebased": true, "baseline": .int(baseline)])
    }

    static let discardDraft = BuiltinTool.composite(
        name: "discard_draft", title: "丢弃草稿",
        description: "丢弃你的一份草稿或还没采用的建议，工程和日志都不动。不给 draft 就是你打开的草稿。",
        schema: BuiltinTool.schema(["draft": draftProperty]), discarded: true
    ) { tools, args, actor, request in
        let id = try args.optionalInt("draft", in: 1...Int64.max)
        guard let r = try await tools.endpoint.discardDraft(id, actor: actor, request: request) else {
            throw ToolArgumentError(message: "你没有打开的草稿，要给 draft（用 read_draft 查 id）")
        }
        return try AgentTools.compositeReceipt(r, discarded: true)
    }

    private static func target(_ tools: AgentTools, _ args: ToolArguments, _ actor: String) async throws -> Int64 {
        if let id = try args.optionalInt("draft", in: 1...Int64.max) { return id }
        guard let id = await tools.endpoint.openDraft(of: actor) else {
            throw ToolArgumentError(message: "你没有打开的草稿，要给 draft（用 read_draft 查 id）")
        }
        return id
    }

    private static func outcome(_ receipt: ProposeReceipt) -> ToolResult {
        let fields: [String: JSONValue]
        switch receipt.outcome {
        case .pending(let id):
            fields = ["status": "pending", "draft": .int(id)]
        case .adopted(let id, let receipt):
            fields = ["status": "adopted", "draft": .int(id), "seq": .int(receipt.seq)]
        case .conflicts(let id, let found):
            fields = ["status": "conflicts", "draft": .int(id), "conflicts": .array(found.map(conflictJSON))]
        }
        return .ok(AgentTools.receiptJSON(fields, duplicate: receipt.duplicate))
    }

    static func draftJSON(_ v: DraftView) -> JSONValue {
        let steps: [JSONValue] = v.steps.enumerated().map {
            ["n": .int(Int64($0.offset + 1)), "command": .string($0.element.name),
             "params": AgentTools.embedded($0.element.params)]
        }
        var o: [String: JSONValue] = [
            "id": .int(v.id), "actor": .string(v.actor), "status": .string(v.status.rawValue), "title": .string(v.title),
            "baseline": .int(v.baseline), "steps": .array(steps), "conflicts": .array(v.conflicts.map(conflictJSON))]
        if v.status == .adopted { o["adoptedSeq"] = .int(v.adoptedSeq) }
        return .object(o)
    }

    static func conflictJSON(_ c: DraftConflict) -> JSONValue {
        ["step": .int(Int64(c.step)), "command": .string(c.command), "target": .string(c.target), "seq": .int(c.seq),
         "actor": .string(c.actor), "reason": .string(c.reason)]
    }
}
