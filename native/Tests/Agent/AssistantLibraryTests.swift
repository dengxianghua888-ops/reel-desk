// 助手库：定义的校验、带版本号的文件存储（只有用户能确认保存）、三种自建方式都只出待确认的定义。
// 生成用本地假模型（ScriptedModel、Gate 在 AssistantTests.swift），不连网。
import Agent
import Foundation
import Kernel
import Testing

@Suite struct AssistantLibraryTests {
    func registered(_ rig: Rig) -> Set<String> { Set(rig.tools.list().compactMap { $0["name"]?.stringValue }) }

    func submit(_ id: String, _ def: [String: JSONValue]) -> ModelResponse {
        ModelResponse(content: [ContentBlock.toolUse(id: id, name: "submit_assistant", input: .object(def))],
                      stopReason: "tool_use")
    }

    let subtitleReviewer: [String: JSONValue] = [
        "name": "字幕位置评审", "kind": "reviewer", "summary": "看文字是否出画", "instructions": "只看文字片段的位置。",
        "tools": ["read_project", "read_frame", "move_clip"], "effort": "low", "scopes": ["project_structure", "frames"],
    ]

    @Test func libraryKeepsConfirmedDefinitionsInAVersionedFile() async throws {
        let rig = try await Rig(start: false)
        let dir = try scratchDirectory()
        let library = AssistantLibrary(directory: dir, tools: rig.tools)
        for b in BuiltinAssistants.all { _ = try b.validate(registered: registered(rig)) }  // 内置的都合格
        #expect(try library.all().map(\.id) == ["builtin.editor", "builtin.pacing", "builtin.qc", "builtin.writer",
                                                 "builtin.storyboard"])

        let maker = AssistantMaker(model: ScriptedModel([]), tools: rig.tools, consent: Gate(allow: []))
        let proposal = try maker.fromTemplate("builtin.pacing", name: "我的节奏")
        #expect(proposal.origin == .template("builtin.pacing") && proposal.definition.kind == .reviewer)
        #expect(try library.saved().isEmpty && !FileManager.default.fileExists(atPath: library.path))  // 只是待确认
        for agent in ["agent:我的节奏", "auto:agent:x"] {
            #expect(throws: AssistantLibraryError.notUser(agent)) { try library.confirm(proposal, by: agent) }
        }
        let saved = try library.confirm(proposal, by: "user")
        #expect(saved.id.hasPrefix("a-") && saved.name == "我的节奏")
        let file = try JSONValue.parse(try Data(contentsOf: URL(fileURLWithPath: library.path)))
        #expect(file["format"] == "editing-agent/assistants" && file["version"] == 1)
        #expect(throws: AssistantLibraryError.duplicateName("我的节奏")) { try library.confirm(proposal, by: "user") }
        var clash = proposal
        clash.definition.name = "技术质检"
        #expect(throws: AssistantLibraryError.duplicateName("技术质检")) { try library.confirm(clash, by: "user") }

        let reopened = AssistantLibrary(directory: dir, tools: rig.tools)
        #expect(try reopened.saved() == [saved] && reopened.find(saved.id) == saved)
        #expect(throws: AssistantLibraryError.builtin("通用剪辑")) { try reopened.remove("builtin.editor", by: "user") }
        #expect(throws: AssistantLibraryError.notUser("agent:x")) { try reopened.remove(saved.id, by: "agent:x") }
        try reopened.remove(saved.id, by: "user")
        #expect(try reopened.saved().isEmpty)

        // 新版本写的、读不懂的：报错，不覆盖。
        for (text, error) in [(#"{"format":"editing-agent/assistants","version":4,"assistants":[]}"#,
                               AssistantLibraryError.newerFormat(4)),
                              ("不是 JSON", nil)] as [(String, AssistantLibraryError?)] {
            try Data(text.utf8).write(to: URL(fileURLWithPath: library.path))
            #expect(throws: (any Error).self) { try library.confirm(proposal, by: "user") }
            if let error { #expect(throws: error) { try library.saved() } }
            #expect(String(decoding: try Data(contentsOf: URL(fileURLWithPath: library.path)), as: UTF8.self) == text)
        }
    }

    // 内置助手的编辑命令从内核登记表生成（BuiltinAssistants.edits）：以后内核再加命令，漏了就红。

    @Test func everyRegisteredCommandIsEitherAnEditOrExcluded() {
        let edits = Set(BuiltinAssistants.edits), excluded = Set(BuiltinAssistants.excluded.keys)
        let unplaced = CommandRegistry.standard.names.filter { edits.contains($0) == excluded.contains($0) }
        #expect(unplaced.isEmpty, "这些登记的命令要么进 edits，要么写进排除表（只能一边）：\(unplaced)")
    }

    @Test func excludedCommandsAreStillRegistered() {
        let stale = Set(BuiltinAssistants.excluded.keys).subtracting(CommandRegistry.standard.names)
        #expect(stale.isEmpty, "排除表里有已经不登记的命令：\(stale.sorted())")
    }

    @Test func noBuiltinAssistantCanAdopt() {
        for d in BuiltinAssistants.all {
            #expect(!d.tools.contains("adopt_draft") && !d.tools.contains("set_auto_adopt"), "\(d.name) 能采用")
        }
    }

    /// 通用剪辑能用全部读取工具：read_project 只给这一页用到的素材，没放上时间线的要靠 read_assets 才看得到。
    @Test func theGeneralEditorCanReadEverything() throws {
        let editor = try #require(BuiltinAssistants.all.first { $0.id == "builtin.editor" })
        let missing = AssistantDefinition.readTools.subtracting(editor.tools)
        #expect(missing.isEmpty, "通用剪辑缺读取工具：\(missing.sorted())")
    }

    @Test func editsHoldNoDraftOrUndoCommands() {
        let lifecycle: Set = ["adopt_draft", "set_auto_adopt", "propose", "rebase_draft", "discard_draft", "undo", "redo"]
        #expect(lifecycle.isDisjoint(with: BuiltinAssistants.edits))
    }

    @Test func definitionsAreValidated() async throws {
        let rig = try await Rig(start: false)
        let tools = registered(rig)
        let good = try AssistantDefinition(json: .object(subtitleReviewer))
        #expect(try good.validate(registered: tools).scopes == [.projectStructure, .frames])
        var bad = subtitleReviewer
        bad["scopes"] = ["secrets"]
        #expect(throws: (any Error).self) { try AssistantDefinition(json: .object(bad)) }
        let cases: [(String, JSONValue, String)] = [
            ("tools", ["read_project", "format_disk"], "format_disk"), ("tools", ["move_clip"], "读取工具"),
            ("effort", "ultra", "effort"), ("name", "  ", "名字"), ("tools", [], "至少"),
        ]
        for (key, value, says) in cases {
            var def = subtitleReviewer
            def[key] = value
            do {
                _ = try AssistantDefinition(json: .object(def)).validate(registered: tools)
                Issue.record("\(key)=\(value) 应当不合格")
            } catch {
                #expect("\(error)".contains(says), "\(error)")
            }
        }
    }

    /// 从描述生成：只给 submit_assistant，不合格的回错误让模型改；工程数据一点不发，不问同意；不自动保存。
    @Test func descriptionIsGeneratedAndValidatedWithoutProjectData() async throws {
        let rig = try await Rig(start: false)
        _ = try await rig.endpoint.perform(name: "insert_clip", params: JSONValue.object(insertArgs("c1")).data, actor: "user")
        var wrong = subtitleReviewer
        wrong["tools"] = ["read_project", "format_disk"]
        let model = ScriptedModel([submit("u1", wrong), submit("u2", subtitleReviewer),
                                   ModelResponse(content: [ContentBlock.text("写好了")], stopReason: "end_turn")])
        let gate = Gate(allow: Set(DataScope.allCases))
        let maker = AssistantMaker(model: model, tools: rig.tools, consent: gate)
        let proposal = try await maker.fromDescription("一个只看字幕位置的评审")
        #expect(proposal.origin == .description && proposal.definition.name == "字幕位置评审")
        #expect(proposal.definition.tools == ["read_project", "read_frame", "move_clip"])

        let requests = await model.requests
        #expect(requests.map { $0.tools.map(\.name) } == Array(repeating: ["submit_assistant"], count: 3))
        let rejected = try #require(requests[1].messages.last?.content.first)
        #expect(rejected["is_error"] == true && inner(rejected).contains("format_disk"))
        let sent = requests.flatMap(\.messages).map(\.json.text).joined()
        #expect(!sent.contains("/片/a1.mov") && !sent.contains("\"c1\"") && sent.contains("一个只看字幕位置的评审"))
        #expect(await gate.asked.isEmpty)

        // 模型一直不交：提醒一次，还不交就报错。
        let silent = ScriptedModel([ModelResponse(content: [ContentBlock.text("好")], stopReason: "end_turn"),
                                    ModelResponse(content: [ContentBlock.text("好")], stopReason: "end_turn")])
        await #expect(throws: AssistantLibraryError.self) {
            try await AssistantMaker(model: silent, tools: rig.tools, consent: gate).fromDescription("随便")
        }
        #expect(await silent.requests.count == 2)
    }

    /// 从一次会话存成：只带用户说过的话和用过的工具名，不带工具结果。
    @Test func sessionBecomesAProposal() async throws {
        let rig = try await Rig(start: false)
        let session = Assistant(model: ScriptedModel([
            ModelResponse(content: [ContentBlock.toolUse(id: "u1", name: "read_project", input: [:]),
                                    ContentBlock.toolUse(id: "u2", name: "insert_clip", input: .object(insertArgs("c1")))],
                          stopReason: "tool_use"),
            ModelResponse(content: [ContentBlock.text("放好了")], stopReason: "end_turn"),
        ]), tools: rig.tools, consent: Gate(allow: Set(DataScope.allCases)))
        _ = try await session.send("开头放一段素材")
        var def = subtitleReviewer
        def["name"] = "开头放素材"
        def["kind"] = "editor"
        def["tools"] = ["read_project", "insert_clip", "propose"]
        let model = ScriptedModel([submit("s1", def), ModelResponse(content: [ContentBlock.text("好")], stopReason: "end_turn")])
        let proposal = try await AssistantMaker(model: model, tools: rig.tools, consent: Gate(allow: [])).fromSession(session)
        #expect(proposal.origin == .session && proposal.definition.name == "开头放素材")
        let digest = try #require(await model.requests.first?.messages.first?.content.first?["text"]?.stringValue)
        #expect(digest.contains("开头放一段素材") && digest.contains("read_project、insert_clip"))
        #expect(!digest.contains("tracks") && !digest.contains("/片/a1.mov"))
    }

    /// 执行者按 id：改名前后的采用日志都对回同一个助手，显示名从库里查。
    @Test func actorStaysTheSameAcrossRename() async throws {
        let rig = try await Rig(start: false)
        let library = AssistantLibrary(directory: try scratchDirectory(), tools: rig.tools)
        let maker = AssistantMaker(model: ScriptedModel([]), tools: rig.tools, consent: Gate(allow: []))
        var saved = try library.confirm(try maker.fromTemplate("builtin.editor", name: "剪开头"), by: "user")
        for (clip, name, start) in [("c1", "剪开头", Ticks(0)), ("c2", "剪片头", second)] {
            saved.name = name
            saved = try library.confirm(ProposedAssistant(definition: saved, origin: .template("builtin.editor")), by: "user")
            let model = ScriptedModel([
                ModelResponse(content: [ContentBlock.toolUse(id: "u-\(clip)", name: "insert_clip",
                                                             input: .object(insertArgs(clip, start: start)))], stopReason: "tool_use"),
                ModelResponse(content: [ContentBlock.text("好")], stopReason: "end_turn"),
            ])
            _ = try await Assistant(model: model, tools: rig.tools, consent: Gate(allow: Set(DataScope.allCases)),
                                    config: AssistantConfig(definition: saved)).send("放一段")
            guard case .pending(let d) = try await rig.endpoint.propose(actor: saved.actor, title: name).outcome else {
                Issue.record("应当待采用")
                return
            }
            _ = try await rig.endpoint.adoptDraft(d, actor: "user")
        }
        let adopts = try await rig.endpoint.entries(after: 0, limit: 100).filter { $0.name == "adopt_draft" }
        let authors = try adopts.map { try JSONValue.parse($0.params)["author"]?.stringValue }
        #expect(saved.id.hasPrefix("a-") && authors == ["agent:" + saved.id, "agent:" + saved.id])
        #expect(try library.displayName(ofActor: saved.actor) == "剪片头")
        #expect(try library.displayName(ofActor: saved.reviewActor) == "剪片头·评审")
        #expect(try library.displayName(ofActor: "agent:builtin.qc·评审") == "技术质检·评审")
        #expect(try library.displayName(ofActor: Assistant.actorName) == nil)
        try library.remove(saved.id, by: "user")
        #expect(try library.displayName(ofActor: saved.actor) == nil)
    }
}
