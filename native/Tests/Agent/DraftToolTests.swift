// 编辑会话的工具：命令进草稿 → propose 交建议 → 用户采用（或工程开了自动采用时立刻采用）→ read_draft、
// read_changes 看结果；冲突时 rebase 或丢弃。Agent 的工具清单里没有采用和开关自动采用。
import Agent
import Foundation
import Kernel
import Testing

func expectReplay(_ original: JSONValue, _ replay: JSONValue, at location: SourceLocation = #_sourceLocation) {
    var fields = replay.objectValue
    #expect(fields?.removeValue(forKey: "duplicate") == true, sourceLocation: location)
    #expect(fields == original.objectValue, sourceLocation: location)
}

/// 两次调用都到达写入口才放行，确保它们在算计划前都没有查到键。
private actor Pair {
    private var first: CheckedContinuation<Void, Never>?
    func arrive() async {
        if let first { first.resume(); return }
        await withCheckedContinuation { first = $0 }
    }
}

func raceTool(_ rig: Rig, _ tool: String, _ args: [String: JSONValue], actor: String) async throws -> JSONValue {
    let gate = Pair()
    let endpoint = ProbeEndpoint(engine: rig.endpoint, beforeToolCommit: { await gate.arrive() })
    let tools = AgentTools(endpoint: endpoint, media: rig.media)
    async let a = tools.call(tool, arguments: args, actor: actor)
    async let b = tools.call(tool, arguments: args, actor: actor)
    let replies = try await [a, b].map { try #require($0?.structured, "\(String(describing: $0))") }
    let original = try #require(replies.first { $0["duplicate"] == nil })
    expectReplay(original, try #require(replies.first { $0["duplicate"] == true }))
    return original
}

@Suite struct DraftToolTests {
    let agent = "agent:t 1.0"

    /// 调一个工具，要求成功，返回结构化结果。
    func run(_ rig: Rig, _ tool: String, _ args: [String: JSONValue] = [:]) async throws -> JSONValue {
        try await run(rig.tools, tool, args)
    }

    private func run(_ tools: AgentTools, _ tool: String, _ args: [String: JSONValue]) async throws -> JSONValue {
        let r = try #require(await tools.call(tool, arguments: args, actor: agent))
        guard !r.isError else { throw TestError("\(tool) 出错：\(r.content)") }
        return try #require(r.structured)
    }

    @Test func commandRequestCanRetryAfterFailureAndAfterRestart() async throws {
        let rig = try await Rig(start: false)
        let key: JSONValue = " 剪一刀 "
        let args: [String: JSONValue] = ["clip": "c1", "at": .int(second), "newID": "c2", "request_key": key]
        #expect(await rig.tools.call("split_clip", arguments: args, actor: agent)?.isError == true)
        _ = try await run(rig, "insert_clip", insertArgs("c1", length: 3 * second))
        let first = try await run(rig, "split_clip", args)
        #expect(first["steps"] == 2)
        expectReplay(first, try await run(rig, "split_clip", args))
        let changed = args.merging(["clip": "c2", "at": .int(2 * second), "newID": "c3"]) { _, new in new }
        let conflict = await rig.tools.call("split_clip", arguments: changed, actor: agent)
        #expect(conflict?.isError == true && conflict?.content.first?["text"]?.stringValue?.contains("请求键「 剪一刀 」") == true)
        await rig.endpoint.close()
        let reopened = try Engine.open(rig.dbPath)
        expectReplay(first, try await run(AgentTools(endpoint: reopened), "split_clip", args))
        let id = try #require(first["draft"]?.intValue)
        #expect(try await reopened.draft(id)?.steps.count == 2)
        #expect(await reopened.lastSeq == 1)
        await reopened.close()
    }

    @Test func proposeRequestDoesNotSubmitTheNextDraft() async throws {
        let rig = try await Rig(start: false)
        let args: [String: JSONValue] = ["title": "放一段", "request_key": "propose"]
        _ = try await run(rig, "insert_clip", insertArgs("c1"))
        let first = try await run(rig, "propose", args)
        let next = try await run(rig, "insert_clip", insertArgs("c2"))
        expectReplay(first, try await run(rig, "propose", args))
        #expect(await rig.endpoint.openDraft(of: agent) == next["draft"]?.intValue)
        #expect(await rig.endpoint.liveDrafts().count == 2)
        #expect(await rig.endpoint.lastSeq == 1)
    }

    @Test func undoAndRedoRequestsDoNotMoveAnotherStep() async throws {
        let rig = try await Rig(start: false)
        let draft = try await run(rig, "insert_clip", insertArgs("c1"))
        _ = try await run(rig, "insert_clip", insertArgs("c2", start: second))
        for (tool, steps) in [("undo", 1), ("redo", 2)] {
            let args: [String: JSONValue] = ["request_key": .string(tool)]
            let first = try await run(rig, tool, args)
            #expect(first["done"] == true && first["steps"] == .int(Int64(steps)))
            expectReplay(first, try await run(rig, tool, args))
            let id = try #require(draft["draft"]?.intValue)
            #expect(try await rig.endpoint.draft(id)?.steps.count == steps)
        }
        #expect(await rig.endpoint.lastSeq == 1)
    }

    @Test(arguments: [false, true]) func discardRequestCanRetryAndReplay(explicit: Bool) async throws {
        let rig = try await Rig(start: false)
        var args: [String: JSONValue] = ["request_key": "discard"]
        if explicit { args["draft"] = 1 }
        let missing = await rig.tools.call("discard_draft", arguments: args, actor: agent)
        #expect(missing?.isError == true)
        #expect(try rawInt(rig.dbPath, "SELECT count(*) FROM request") == 0)
        let first = try await run(rig, "insert_clip", insertArgs("c1"))
        let discarded = try await raceTool(rig, "discard_draft", args, actor: agent)
        #expect(discarded["discarded"] == true && discarded["draft"] == first["draft"])
        #expect(await rig.endpoint.openDraft(of: agent) == nil)
        let next = try await run(rig, "insert_clip", insertArgs("c2"))
        expectReplay(discarded, try await run(rig, "discard_draft", args))
        let changed = args.merging(["draft": try #require(next["draft"])]) { _, new in new }
        let conflict = await rig.tools.call("discard_draft", arguments: changed, actor: agent)
        #expect(conflict?.isError == true && conflict?.content.first?["text"]?.stringValue?.contains("请求键「discard」") == true)
        await rig.endpoint.close()
        let reopened = try Engine.open(rig.dbPath)
        expectReplay(discarded, try await run(AgentTools(endpoint: reopened), "discard_draft", args))
        #expect(await reopened.openDraft(of: agent) == next["draft"]?.intValue)
        #expect(await reopened.lastSeq == 1)
        await reopened.close()
    }

    @Test func importRequestCanRetryAndReplay() async throws {
        let rig = try await Rig(start: false)
        let args: [String: JSONValue] = ["path": "/片/b.mov", "request_key": "import"]
        #expect(await rig.tools.call("import_media", arguments: args, actor: agent)?.isError == true)
        #expect(try rawInt(rig.dbPath, "SELECT count(*) FROM request") == 0)
        rig.media.importer = FakeImporter()
        let first = try await raceTool(rig, "import_media", args, actor: agent)
        #expect(first["clipIds"] == ["imp1"] && first["steps"] == 2 && first["at"] == 0)
        #expect(try await rig.endpoint.toolReplay(actor: agent, key: "import", tool: "import_media",
                                                  arguments: #"{"path":"/片/b.mov"}"#)?.duplicate == true)
        rig.media.importer = nil
        expectReplay(first, try await run(rig, "import_media", args))
        let changed = args.merging(["path": "/片/c.mov"]) { _, new in new }
        let conflict = await rig.tools.call("import_media", arguments: changed, actor: agent)
        #expect(conflict?.isError == true && conflict?.content.first?["text"]?.stringValue?.contains("请求键「import」") == true)
        await rig.endpoint.close()
        let reopened = try Engine.open(rig.dbPath)
        expectReplay(first, try await run(AgentTools(endpoint: reopened), "import_media", args))
        #expect(await reopened.liveDrafts().first?.steps.map(\.name) == ["import_asset", "insert_clip"])
        #expect(await reopened.lastSeq == 1)
        await reopened.close()
    }

    /// 验收那一段不经界面：导入、剪三刀、加标题、提交；工程开了自动采用（测试以用户身份开），提交就采用，再导出。
    @Test func autoAdoptedProposalReachesTheProject() async throws {
        let rig = try await Rig(start: false)
        rig.media.importer = FakeImporter()
        rig.media.exporter = FakeExporter()
        _ = try await rig.endpoint.setAutoAdopt(true, actor: "user")
        #expect(try await run(rig, "import_media", ["path": "/片/a.mov"])["clipIds"] == ["imp1"])
        _ = try await run(rig, "split_clip", ["clip": "imp1", "at": .int(second / 4), "newID": "p2"])
        _ = try await run(rig, "split_clip", ["clip": "p2", "at": .int(second / 2), "newID": "p3"])
        _ = try await run(rig, "delete_clip", ["clip": "p2", "ripple": true])
        _ = try await run(rig, "add_text", ["track": "t1", "id": "x1", "start": 0, "end": .int(second / 2),
                                            "title": ["text": "开场", "x": 500, "y": 800, "size": 64]])
        let proposed = try await run(rig, "propose", ["title": "粗剪"])
        #expect(proposed["status"] == "adopted" && proposed["seq"] == 3)
        let entry = try #require(try await rig.endpoint.entries(after: 2, limit: 1).first)
        #expect(entry.name == "adopt_draft" && entry.actor == "auto:" + agent)
        let project = try await run(rig, "read_project")
        #expect(project["source"] == "project" && project["clipCount"] == 3 && project["duration"] == .int(3 * second / 4))
        let id = try #require(proposed["draft"])
        let adopted = try await run(rig, "read_draft", ["draft": id])
        #expect(adopted["status"] == "adopted" && adopted["adoptedSeq"] == 3)
        #expect(try await run(rig, "export_video")["path"] == "/默认/成片.mp4")
    }

    /// 没开自动采用：提交后待审，工程不动；Agent 采用不了；用户采用后 read_draft、read_changes 看得到。
    @Test func proposalWaitsForTheUser() async throws {
        let rig = try await Rig(start: false)
        _ = try await run(rig, "insert_clip", insertArgs("c1"))
        let proposed = try await run(rig, "propose", ["title": "放一段"])
        #expect(proposed["status"] == "pending")
        let id = try #require(proposed["draft"]?.intValue)
        for hidden in ["adopt_draft", "set_auto_adopt"] {
            #expect(await rig.tools.call(hidden, arguments: ["draft": .int(id), "on": true], actor: agent) == nil)
        }
        _ = await rig.tools.call("insert_clip", arguments: insertArgs("o1", track: "v2"), actor: "agent:other 1.0")
        let mine = try await run(rig, "read_draft")  // 只列自己的，别的 Agent 的草稿不在里面
        #expect(mine["drafts"]?.arrayValue?.map { $0["status"] } == ["pending"])
        let pending = try #require(mine["drafts"]?.arrayValue?.first)
        #expect(pending["title"] == "放一段" && pending["steps"]?.arrayValue?.first?["command"] == "insert_clip")
        #expect(try rig.journalCount() == 1)
        #expect(try await run(rig, "undo")["done"] == false)  // 提交了就不在草稿里了

        guard case .adopted = try await rig.endpoint.adoptDraft(id, actor: "user") else {
            Issue.record("应当采用")
            return
        }
        #expect(try await run(rig, "read_draft", ["draft": .int(id)])["adoptedSeq"] == 2)
        let changes = try await run(rig, "read_changes", ["after": 1])
        let entry = try #require(changes["changes"]?.arrayValue?.first)
        #expect(entry["command"] == "adopt_draft" && entry["actor"] == "user")
        #expect(try await run(rig, "read_draft")["drafts"] == [])
    }

    /// 基线之后用户碰了草稿碰过的片段：提交时冲突、草稿过期、不能再加步；rebase 还冲突，只能丢弃。
    /// 不相干的改动 rebase 得过去，基线挪到最新。
    @Test func conflictsAreReportedAndTheDraftCanBeRebasedOrDropped() async throws {
        let rig = try await Rig(start: false)
        _ = try await rig.endpoint.perform(InsertClip(track: "v1", clip: Clip(id: "c1", asset: "a1", sourceIn: 0,
                                                                                 sourceOut: second, start: 0)), actor: "user")
        _ = try await run(rig, "delete_clip", ["clip": "c1", "ripple": false])
        _ = try await rig.endpoint.perform(MoveClip(clip: "c1", track: "v1", start: 2 * second), actor: "user")
        let proposed = try await run(rig, "propose", ["title": "删 c1"])
        #expect(proposed["status"] == "conflicts" && proposed["conflicts"]?.arrayValue?.isEmpty == false)
        let more = try #require(await rig.tools.call("insert_clip", arguments: insertArgs("c2", start: 5 * second), actor: agent))
        #expect(more.isError)
        let rebased = try await run(rig, "rebase_draft")
        #expect(rebased["rebased"] == false && rebased["conflicts"]?.arrayValue?.isEmpty == false)
        #expect(try await run(rig, "discard_draft")["discarded"] == true)
        #expect(try await run(rig, "read_draft")["drafts"] == [])
        #expect(try rig.journalCount() == 3)

        _ = try await run(rig, "insert_clip", insertArgs("c3", track: "v2"))
        _ = try await rig.endpoint.perform(name: "insert_clip", params: JSONValue.object(insertArgs("u1", track: "v3")).data,
                                           actor: "user")
        let moved = try await run(rig, "rebase_draft")
        #expect(moved["rebased"] == true && moved["baseline"] == 4)
        #expect(try await run(rig, "read_project")["clipCount"] == 3)  // c1、u1 加上草稿里的 c3
    }

    /// 取画面和读工程一样：默认看自己的草稿，source 填 project 看工程；提交以后没有打开的草稿，看工程。
    @Test func frameDefaultsToTheDraft() async throws {
        let rig = try await Rig(start: false)
        let frames = SeenFrames()
        rig.media.frames = frames
        _ = try await rig.endpoint.perform(name: "insert_clip", params: JSONValue.object(insertArgs("u1", track: "v2")).data,
                                           actor: "user")
        let mine = try await run(rig, "insert_clip", insertArgs("c1"))
        let draft = try await run(rig, "read_frame", ["at": 0])
        #expect(draft["source"] == "draft" && draft["draft"] == mine["draft"] && draft["width"] == 1024)
        let project = try await run(rig, "read_frame", ["at": 0, "source": "project"])
        #expect(project["source"] == "project" && project["draft"] == nil)
        _ = await rig.tools.call("insert_clip", arguments: insertArgs("o1", track: "v3"), actor: "agent:other 1.0")
        _ = try await run(rig, "propose", ["title": "放一段"])
        #expect(try await run(rig, "read_frame", ["at": 0])["source"] == "project")
        #expect(frames.clips.map(Set.init) == [["c1", "u1"], ["u1"], ["u1"]])  // 别的 Agent 的草稿不在里面
        let bad = try #require(await rig.tools.call("read_frame", arguments: ["at": 0, "source": "mine"], actor: agent))
        #expect(bad.isError && bad.content.first?["text"]?.stringValue?.hasPrefix("参数不对") == true)
    }

    /// 草稿满了（上限 3）：内核报 draftFull，命令和导入的错补「先 propose」、别的错不补，导入整个撤掉；交上去再发命令开新草稿。
    @Test func aFullDraftTellsTheAgentToProposeFirst() async throws {
        let rig = try await Rig(start: false, options: StoreOptions(draftMaxSteps: 3))
        rig.media.importer = FakeImporter()
        func say(_ tool: String, _ args: [String: JSONValue]) async -> String {
            await rig.tools.call(tool, arguments: args, actor: agent)?.content.first?["text"]?.stringValue ?? ""
        }
        _ = try await run(rig, "insert_clip", insertArgs("c1"))
        #expect(!(await say("insert_clip", insertArgs("c2"))).contains("propose"))  // 重叠：别的错不补
        _ = try await run(rig, "insert_clip", insertArgs("c2", start: second))
        let ask = "先交上去再开新的", full = "已经 3 步，" + ask, hint = "。先调 propose 交上这一份，再发命令就开新草稿接着改"
        let before = try #require(await rig.endpoint.liveDrafts().first)
        let args: [String: JSONValue] = ["path": "/片/b.mov", "request_key": "over-limit"]
        let imp = await say("import_media", args)
        let after = try #require(await rig.endpoint.liveDrafts().first)
        #expect(after.steps == before.steps && after.document == before.document)
        #expect(try rawInt(rig.dbPath, "SELECT count(*) FROM request") == 0)
        _ = try await run(rig, "insert_clip", insertArgs("c3", start: 2 * second))  // 导入整个撤掉了才放得进
        let cmd = await say("insert_clip", insertArgs("c4", start: 3 * second))
        #expect(imp.hasPrefix("导入没成") && imp.contains("已经 2 步，" + ask + hint)
                && cmd.contains(full + "。草稿和工程都没有改动" + hint))
        await #expect(throws: KernelError.draftFull(steps: 3)) {
            try await rig.endpoint.performInDraft(name: "insert_clip", params: JSONValue.object(insertArgs("c9")).data, actor: agent)
        }
        let sent = try await run(rig, "propose", ["title": "满了"]), next = try await run(rig, "insert_clip", insertArgs("c9"))
        #expect(next["steps"] == 1 && next["draft"] != sent["draft"])
        let retried = try await run(rig, "import_media", args)
        #expect(retried["steps"] == 3 && retried["duplicate"] == nil)
        let propose = rig.tools.list().first { $0["name"] == "propose" }?["description"]?.stringValue ?? ""
        for text in [propose, Assistant.defaultSystem] {
            #expect(text.contains("最多 \(StoreOptions.draftMaxSteps) 步") && text.contains(ask) && text.contains("先 propose"))
        }
    }
}
