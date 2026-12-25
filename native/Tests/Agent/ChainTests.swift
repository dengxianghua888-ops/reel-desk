// 编剧和分镜链：编剧出稿、分镜出镜头表、对着素材列缺口；策划只读、不给 propose；交来的结果当场核对；
// 每步存到作品目录，重开读回来。本地假模型（ScriptedModel、Gate 在 AssistantTests.swift），不连网。
import Agent
import Foundation
import Kernel
import Testing

@Suite struct ChainTests {
    func call(_ id: String, _ name: String, _ input: JSONValue) -> ModelResponse {
        ModelResponse(content: [ContentBlock.toolUse(id: id, name: name, input: input)], stopReason: "tool_use")
    }

    func say(_ text: String) -> ModelResponse { ModelResponse(content: [ContentBlock.text(text)], stopReason: "end_turn") }

    let script: JSONValue = ["title": "新品开箱", "beats": [["text": "先看外观", "seconds": 3], ["text": "再讲续航", "seconds": 5.5]]]
    let shots: JSONValue = ["shots": [["beat": "b1", "visual": "盒子特写", "seconds": 3],
                                      ["beat": "b2", "visual": "充电画面", "seconds": 5.5]]]

    /// 再登记几段素材（a1 之外）。
    func register(_ engine: Engine, _ ids: [String]) async throws {
        for id in ids {
            let media = MediaInfo(duration: 10 * second, width: 1920, height: 1080, frameDuration: second / 25,
                                  variableFrameRate: false, codec: "avc1", bitDepth: 8, transfer: "BT.709", primaries: "BT.709",
                                  matrix: "BT.709", rotation: 0, hasAudio: true)
            _ = try await engine.perform(ImportAsset(asset: Asset(id: id, path: "/片/\(id).mov", bookmark: Data(), size: 1,
                                                                  modified: 0, fingerprint: id, media: media)), actor: "user")
        }
    }

    @Test func chainWritesBoardsAndListsTheGaps() async throws {
        let rig = try await Rig(start: false)
        try await register(rig.endpoint, ["b1", "b2", "b3"])
        let model = ScriptedModel([
            call("w1", "submit_script", script), say("写好了"),
            call("s0", "read_project", [:]), call("s1", "submit_shots", shots), say("分好了"),
            // 素材一页一页读：每页 2 条，接着读用 next。
            call("f1", "read_assets", ["limit": 2]), call("f2", "read_assets", ["limit": 2, "after": "b1"]),
            call("f3", "submit_footage", ["shots": [["shot": "s1", "asset": "b2", "note": "有盒子"],
                                                    ["shot": "s2", "asset": .null, "note": "缺充电画面，要补拍"]]]),
            say("配好了"),
        ])
        let gate = Gate(allow: Set(DataScope.allCases))
        let store = ChainStore(workDirectory: try scratchDirectory())
        let chain = try StoryChain(request: "拍一条新品开箱", model: model, tools: rig.tools, consent: gate, store: store)

        let written = try await chain.write()
        #expect(written.title == "新品开箱" && written.beats.map(\.id) == ["b1", "b2"] && written.beats[1].seconds == 5.5)
        #expect(try await chain.storyboard().map(\.beat) == ["b1", "b2"])
        let gaps = try await chain.findFootage()
        #expect(gaps.map(\.id) == ["s2"] && gaps[0].note == "缺充电画面，要补拍")
        let record = await chain.record
        #expect(record.shots?.first?.asset == "b2" && record.footageChecked)

        // 两页素材都读到了；路径只问一次同意，后面的步骤不再问。
        let requests = await model.requests
        let history = try #require(requests.last).messages.flatMap(\.content)
        let pages = ["f1", "f2"].compactMap { id in history.first { $0["tool_use_id"]?.stringValue == id } }
        #expect(pages.count == 2 && pages.allSatisfy { inner($0).contains("\"more\"") })
        #expect(inner(pages[0]).contains("/片/b1.mov") && inner(pages[1]).contains("/片/b3.mov"))
        #expect(await gate.asked == [[.projectStructure], [.mediaPaths]])
        // 策划只拿到读取工具和交结果的那一个：没有 propose，没有改时间线的命令。
        for r in requests {
            let names = Set(r.tools.map(\.name))
            #expect(names.subtracting(AssistantDefinition.readTools).allSatisfy { $0.hasPrefix("submit_") } && !names.contains("propose"))
        }
        let journal = try rig.journalCount(), drafts = await rig.endpoint.liveDrafts()
        #expect(journal == 4 && drafts.isEmpty)  // 只有登记素材那 4 步，没有草稿

        // 每步存下来，重开读回来接着用。
        let loaded = try #require(try store.load(chain.id))
        let all = try store.all()
        #expect(loaded == record && all == [record])
        let reopened = try StoryChain(record: loaded, model: ScriptedModel([]), tools: rig.tools, consent: gate, store: store)
        #expect(await reopened.record.gaps == gaps)
    }

    @Test func submissionsAreCheckedAndTheModelFixesThem() async throws {
        let rig = try await Rig(start: false)
        let model = ScriptedModel([
            call("w1", "submit_script", ["title": "", "beats": []]), call("w2", "submit_script", script), say("好"),
            call("s1", "submit_shots", ["shots": [["beat": "b9", "visual": "x", "seconds": 0]]]), call("s2", "submit_shots", shots),
            say("好"),
            call("f1", "submit_footage", ["shots": [["shot": "s1", "asset": "zz", "note": ""], ["shot": "s1", "asset": "a1", "note": ""],
                                                    ["shot": "s9", "asset": .null, "note": "x"]]]),
            call("f2", "submit_footage", ["shots": [["shot": "s1", "asset": "a1", "note": ""], ["shot": "s2", "asset": .null, "note": ""]]]),
            call("f3", "submit_footage", ["shots": [["shot": "s1", "asset": "a1", "note": ""],
                                                    ["shot": "s2", "asset": .null, "note": "缺充电画面"]]]),
            say("好"),
        ])
        let chain = try StoryChain(request: "开箱", model: model, tools: rig.tools, consent: Gate(allow: Set(DataScope.allCases)))
        _ = try await chain.write()
        _ = try await chain.storyboard()
        #expect(try await chain.findFootage().map(\.id) == ["s2"])

        let results = await model.requests.flatMap { $0.messages.flatMap(\.content) }.filter { $0["type"] == "tool_result" }
        func rejected(_ id: String) -> String {
            results.first { $0["tool_use_id"]?.stringValue == id && $0["is_error"] == true }.map(inner) ?? ""
        }
        #expect(rejected("w1").contains("title 不能空") && rejected("w1").contains("beats 要有"))
        #expect(rejected("s1").contains("「b9」不是稿子里的段") && rejected("s1").contains("seconds") && rejected("s1").contains("b1、b2"))
        let footage = rejected("f1")
        #expect(footage.contains("「zz」没登记") && footage.contains("s1 交了不止一次") && footage.contains("「s9」不是镜头表里的")
                    && footage.contains("没交：s2"))
        #expect(rejected("f2").contains("s2 是缺口") && rejected("f3").isEmpty)
    }

    @Test func rewritingDropsTheLaterStepsAndOrderIsKept() async throws {
        let rig = try await Rig(start: false)
        let model = ScriptedModel([call("w1", "submit_script", script), say("好"), call("s1", "submit_shots", shots), say("好"),
                                   call("f1", "submit_footage", ["shots": [["shot": "s1", "asset": "a1", "note": ""],
                                                                           ["shot": "s2", "asset": .null, "note": "缺"]]]),
                                   say("好"), call("s2", "submit_shots", shots), say("重分了"),
                                   call("w2", "submit_script", ["title": "短版", "beats": [["text": "一句话", "seconds": 2]]]),
                                   say("改短了")])
        let chain = try StoryChain(request: "开箱", model: model, tools: rig.tools, consent: Gate(allow: Set(DataScope.allCases)))
        await #expect(throws: ChainError.missing("稿子")) { try await chain.storyboard() }
        await #expect(throws: ChainError.missing("镜头表")) { try await chain.findFootage() }
        _ = try await chain.write()
        _ = try await chain.storyboard()
        #expect(try await chain.findFootage().count == 1)
        _ = try await chain.storyboard()  // 重出镜头表：配素材作废
        let redone = await chain.record
        #expect(!redone.footageChecked && redone.gaps.isEmpty && redone.shots?.allSatisfy { $0.asset == nil } == true)
        _ = try await chain.write("短一点")
        let record = await chain.record
        #expect(record.script?.title == "短版" && record.shots == nil && !record.footageChecked && record.gaps.isEmpty)
        let last = try #require(await model.requests.last?.messages.first?.content.first?["text"]?.stringValue)
        #expect(last.contains("上一稿") && last.contains("再讲续航") && last.contains("短一点"))
    }

    /// 没交、存不下、正在跑，都报错，链不变。
    @Test func failedStepsLeaveTheChainAsItWas() async throws {
        let rig = try await Rig(start: false)
        // 模型说完了没交：提醒一次，还没有就报错。
        let model = ScriptedModel([say("我想想"), say("还是没想好")])
        let chain = try StoryChain(request: "开箱", model: model, tools: rig.tools, consent: Gate(allow: []))
        await #expect(throws: ChainError.noOutput("还是没想好")) { try await chain.write() }
        let asked = await model.requests.count, kept = await chain.record.script
        #expect(kept == nil && asked == 2)
        #expect(!rig.tools.leases.isHeld(BuiltinAssistants.writer.actor))

        // 模型中途出错：报错，链不变；出错前同意过的还记着，再来一次不再问。
        let flaky = ScriptedModel([call("r1", "read_project", [:])])
        let gate = Gate(allow: Set(DataScope.allCases))
        let retried = try StoryChain(request: "开箱", model: flaky, tools: rig.tools, consent: gate)
        await #expect(throws: (any Error).self) { try await retried.write() }
        #expect(await retried.record.script == nil)
        await flaky.append([call("r2", "read_project", [:]), call("w1", "submit_script", script), say("好")])
        _ = try await retried.write()
        #expect(await gate.asked == [[.projectStructure]])

        // 存不下（作品目录是个文件）：报错，内存里也不换。
        let blocked = try scratchDirectory() + "/占位"
        try Data().write(to: URL(fileURLWithPath: blocked))
        let unsaved = try StoryChain(request: "开箱", model: ScriptedModel([call("w1", "submit_script", script), say("好")]),
                                     tools: rig.tools, consent: Gate(allow: []), store: ChainStore(workDirectory: blocked))
        await #expect(throws: (any Error).self) { try await unsaved.write() }
        #expect(await unsaved.record.script == nil)

        // 一步还在跑（卡在问同意），再叫就说忙，不会两步一起跑。
        let held = HeldGate()
        let busy = try StoryChain(request: "开箱", model: ScriptedModel([call("r1", "read_project", [:]),
                                                                        call("w1", "submit_script", script), say("好")]),
                                  tools: rig.tools, consent: held)
        let first = Task { try await busy.write() }
        await held.untilAsked()
        await #expect(throws: ChainError.busy) { try await busy.write() }
        await held.release()
        #expect(try await first.value.title == "新品开箱")
    }

    /// 策划只读：带改时间线的工具过不了校验；编剧、分镜位只收策划；要说做什么片子。
    @Test func plannersAreReadOnly() async throws {
        let rig = try await Rig(start: false)
        let registered = Set(rig.tools.list().compactMap { $0["name"]?.stringValue })
        for b in [BuiltinAssistants.writer, BuiltinAssistants.storyboarder] {
            let checked = try b.validate(registered: registered)
            #expect(b.kind == .planner && checked == b)
        }
        var bad = BuiltinAssistants.writer
        bad.tools += ["insert_clip", "propose"]
        #expect(throws: AssistantLibraryError.invalid(["策划只读、不改工程，不能用：insert_clip、propose"])) {
            try bad.validate(registered: registered)
        }
        // 绕过校验塞进来的改时间线工具，跑的时候也不给。
        let model = ScriptedModel([call("w1", "submit_script", script), say("好")])
        _ = try await StoryChain(request: "x", writer: bad, model: model, tools: rig.tools, consent: Gate(allow: [])).write()
        let offered = try #require(await model.requests.first).tools.map(\.name)
        #expect(!offered.contains("insert_clip") && !offered.contains("propose") && offered.contains("submit_script"))
        let editor = BuiltinAssistants.all[0]
        #expect(throws: ChainError.notPlanner(editor.name)) {
            try StoryChain(request: "x", writer: editor, model: ScriptedModel([]), tools: rig.tools, consent: Gate(allow: []))
        }
        #expect(throws: ChainError.emptyRequest) {
            try StoryChain(request: "  ", model: ScriptedModel([]), tools: rig.tools, consent: Gate(allow: []))
        }
    }
}

/// 问同意时卡住，等测试放行。
actor HeldGate: ConsentGate {
    private var asked = false
    private var waiter: CheckedContinuation<Void, Never>?
    private var held: CheckedContinuation<Void, Never>?

    func request(_ scopes: Set<DataScope>) async -> Set<DataScope> {
        asked = true
        waiter?.resume()
        waiter = nil
        await withCheckedContinuation { held = $0 }
        return scopes
    }

    func untilAsked() async {
        if !asked { await withCheckedContinuation { waiter = $0 } }
    }

    func release() {
        held?.resume()
        held = nil
    }
}
