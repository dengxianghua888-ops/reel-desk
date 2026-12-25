// 组队（S21 第一版）：一句话出几版、各在自己的草稿里，并排比；中途打开自动采用时后面的不交；记忆里挑一版不算否了
// 另外几版。真引擎加本地假模型，不连网。
import Agent
import Foundation
import Kernel
import Testing

/// 按系统提示里的「你做第 n 版」把请求分给各版的脚本；某版脚本没给（或用完）就报错。`hook` 在那一版第一次请求时跑。
actor VersionModel: ModelClient {
    private var scripts: [Int: [ModelResponse]]
    private var hooks: [Int: @Sendable () async throws -> Void]
    private let intents: [String]?
    private(set) var requests: [Int: [ModelRequest]] = [:]

    init(_ scripts: [Int: [ModelResponse]], hooks: [Int: @Sendable () async throws -> Void] = [:], intents: [String]? = nil) {
        self.scripts = scripts
        self.hooks = hooks
        self.intents = intents
    }

    func send(_ request: ModelRequest) async throws -> ModelResponse {
        let n = (1...Team.maxVersions).first {
            request.system.contains(intents?[$0 - 1] ?? "你做第 \($0) 版")
        } ?? 0
        requests[n, default: []].append(request)
        if let hook = hooks.removeValue(forKey: n) { try await hook() }
        guard var script = scripts[n], !script.isEmpty else { throw TestError("第 \(n) 版没有脚本") }
        defer { scripts[n] = script }
        return script.removeFirst()
    }
}

@Suite struct TeamTests {
    let editor = BuiltinAssistants.all[0]

    /// 一版：放一段片段，说一句话。
    func places(_ clip: String, at start: Ticks) -> [ModelResponse] {
        [ModelResponse(content: [ContentBlock.toolUse(id: "u-" + clip, name: "insert_clip",
                                                      input: .object(insertArgs(clip, start: start)))], stopReason: "tool_use"),
         ModelResponse(content: [ContentBlock.text("放了 \(clip)")], stopReason: "end_turn")]
    }

    func members(_ n: Int) -> [TeamMember] { (1...n).map { TeamMember(assistant: editor, angle: "思路 \($0)") } }

    @Test func threeVersionsDraftSideBySide() async throws {
        let rig = try await Rig(start: false)
        let model = VersionModel([1: places("c1", at: 0), 2: places("c2", at: second), 3: places("c3", at: 2 * second)])
        let gate = Gate(allow: Set(DataScope.allCases))
        let result = try await Team.run("开头放一段", members: members(3), model: model, tools: rig.tools, consent: gate)

        #expect(result.versions.map(\.state) == [.proposed, .proposed, .proposed] && result.stoppedAt == nil)
        let parts = result.versions.compactMap { TeamActor.parse($0.actor) }
        #expect(parts.map(\.index) == [1, 2, 3] && Set(parts.map(\.round)) == [result.round] && parts.allSatisfy { $0.total == 3 })
        #expect(parts.allSatisfy { AssistantDefinition.id(ofActor: "agent:\($0.assistant)")?.id == editor.id })
        let drafts = result.versions.compactMap(\.draft)
        let journal = try rig.journalCount()
        #expect(Set(drafts).count == 3 && journal == 1)  // 只有登记素材那一步：工程没动，等用户挑
        let live = await rig.endpoint.liveDrafts()
        #expect(Set(live.filter { $0.status == .pending }.map(\.id)) == Set(drafts))
        // 同一个范围三版同时要，只问用户一次；各版的系统提示带自己的思路，工具里没有 propose 和 adopt_draft。
        #expect(await gate.asked.count == 1)
        for n in 1...3 {
            let first = try #require(await model.requests[n]?.first)
            #expect(first.system.contains("思路 \(n)") && !first.tools.contains { ["propose", "adopt_draft"].contains($0.name) })
        }

        // 并排比：每版改了什么、成片多长、几个片段，从草稿算。
        let compared = try await Compare.summarize(drafts, endpoint: rig.endpoint)
        #expect(compared.map(\.added) == [["c1"], ["c2"], ["c3"]] && compared.allSatisfy { $0.steps == 1 && !$0.stale })
        #expect(compared.map(\.duration) == [second, 2 * second, 3 * second] && compared.map(\.clipCount) == [1, 1, 1])
        // 用户采用第 2 版：草稿事件只让第 2 版重算，别的原样留着（第 1 版的步数故意改掉，看它没被重读）。
        let watch = DraftWatch(rig.endpoint)
        let (heard, hear) = AsyncStream.makeStream(of: DraftReread.self)
        _ = watch.listen { hear.yield($0) }
        _ = try await rig.endpoint.adoptDraft(drafts[1], actor: "user")
        var next = heard.makeAsyncIterator(), shown = compared
        shown[0].steps = 99
        let now = try await Compare.refresh(shown, try #require(await next.next()), endpoint: rig.endpoint)
        #expect(now.map(\.status) == [.pending, .adopted, .pending] && now.map(\.steps) == [99, 0, 1])
    }

    /// 并排比按各步差异的先后算：草稿里新放又删的不算，原有的改了算改过，删了算拿掉。
    @Test func compareFollowsTheStepsInOrder() async throws {
        let rig = try await Rig(start: false)
        for (clip, start) in [("a", Ticks(0)), ("b", second)] {
            _ = try await rig.endpoint.perform(name: "insert_clip", params: JSONValue.object(insertArgs(clip, start: start)).data,
                                               actor: "user")
        }
        let actor = "agent:比较"
        let steps: [(String, JSONValue)] = [
            ("insert_clip", .object(insertArgs("n", start: 5 * second))), ("delete_clip", ["clip": "n", "ripple": false]),
            ("trim_clip", ["clip": "a", "edge": "out", "by": .int(-second / 2), "ripple": false]),
            ("delete_clip", ["clip": "b", "ripple": false]),
            ("insert_clip", .object(insertArgs("m", start: 6 * second)))]
        for (name, params) in steps { _ = try await rig.endpoint.performInDraft(name: name, params: params.data, actor: actor) }
        let draft = try #require(await rig.endpoint.openDraft(of: actor))
        let s = try #require(try await Compare.summarize([draft], endpoint: rig.endpoint).first)
        #expect(s.added == ["m"] && s.changed == ["a"] && s.removed == ["b"] && s.steps == 5 && !s.canvasChanged)
        #expect(s.clipCount == 2 && s.duration == 7 * second)
    }

    @Test func oneVersionFailingDoesNotSinkTheOthers() async throws {
        let rig = try await Rig(start: false)
        // 第 2 版放了一段之后模型报错（脚本用完）：起了草稿的由它自己丢掉；第 3 版只说话不动手：没改动。
        let model = VersionModel([1: places("c1", at: 0), 2: Array(places("c2", at: second).prefix(1)),
                                  3: [ModelResponse(content: [ContentBlock.text("不用改")], stopReason: "end_turn")]])
        let result = try await Team.run("看看", members: members(3), model: model, tools: rig.tools,
                                        consent: Gate(allow: Set(DataScope.allCases)))
        guard case .failed = result.versions[1].state else { throw TestError("第 2 版应当失败：\(result.versions[1])") }
        #expect(result.versions[0].state == .proposed && result.versions[2].state == .noChange && result.versions[2].draft == nil)
        let failed = try #require(result.versions[1].draft)
        let view = try #require(try await rig.endpoint.draft(failed))
        #expect(view.status == .discarded && view.closedBy == result.versions[1].actor)
        #expect(!rig.tools.leases.isHeld(result.versions[0].actor))  // 跑完放掉租约
    }

    @Test func autoAdoptStopsTheRest() async throws {
        let rig = try await Rig(start: false)
        // 开着就不跑，不花模型钱。
        _ = try await rig.endpoint.setAutoAdopt(true, actor: "user")
        let idle = VersionModel([:])
        await #expect(throws: TeamError.autoAdopt) {
            try await Team.run("放一段", members: members(2), model: idle, tools: rig.tools,
                               consent: Gate(allow: Set(DataScope.allCases)))
        }
        #expect(await idle.requests.isEmpty)
        _ = try await rig.endpoint.setAutoAdopt(false, actor: "user")

        // 跑到一半用户打开了：第 1 版交上去就采用了，第 2、3 版不交，由各自的执行者丢掉。
        let engine = rig.endpoint
        let model = VersionModel([1: places("c1", at: 0), 2: places("c2", at: second), 3: places("c3", at: 2 * second)],
                                 hooks: [2: { _ = try await engine.setAutoAdopt(true, actor: "user") }])
        let result = try await Team.run("放一段", members: members(3), model: model, tools: rig.tools,
                                        consent: Gate(allow: Set(DataScope.allCases)))
        #expect(result.versions.map(\.state) == [.adopted, .notSubmitted, .notSubmitted] && result.stoppedAt == 1)
        for v in result.versions.dropFirst() {
            let id = try #require(v.draft)
            let view = try #require(try await rig.endpoint.draft(id))
            #expect(view.status == .discarded && view.closedBy == v.actor)
        }
    }

    /// 用户正拖着时间线（占着前台）时打开自动采用：第 1 版交上去是排队等采用，也算停；后面的不交。
    /// 来回次数到顶、回复被截断：半截活不交，草稿由它自己丢掉。
    @Test func unfinishedRunsAreNotSubmitted() async throws {
        let rig = try await Rig(start: false)
        let cut = [places("c1", at: 0)[0], ModelResponse(content: [ContentBlock.text("还没")], stopReason: "max_tokens")]
        let model = VersionModel([1: cut, 2: places("c2", at: second)])
        let result = try await Team.run("放一段", members: members(2), model: model, tools: rig.tools,
                                        consent: Gate(allow: Set(DataScope.allCases)))
        #expect(result.versions.map(\.state) == [.failed("回复被截断，没改完"), .proposed])
        let cutDraft = try #require(result.versions[0].draft)
        let view = try #require(try await rig.endpoint.draft(cutDraft))
        #expect(view.status == .discarded && view.closedBy == result.versions[0].actor)
    }

    @Test func queuedAutoAdoptionAlsoStopsTheRest() async throws {
        let foreground = ForegroundActivity()
        let engine = try Engine.open(try scratchDirectory() + "/p.sqlite", options: StoreOptions(foreground: foreground))
        try await registerTestAsset(engine)
        let busy = foreground.begin("拖动")
        defer { busy.release() }
        let model = VersionModel([1: places("c1", at: 0), 2: places("c2", at: second)],
                                 hooks: [2: { _ = try await engine.setAutoAdopt(true, actor: "user") }])
        let result = try await Team.run("放一段", members: members(2), model: model,
                                        tools: AgentTools(endpoint: engine, media: MediaHooks()),
                                        consent: Gate(allow: Set(DataScope.allCases)))
        #expect(result.versions.map(\.state) == [.proposed, .notSubmitted] && result.stoppedAt == 1)
        #expect(await engine.autoAdoptQueue == [try #require(result.versions[0].draft)])
    }

    @Test func membersAreCheckedBeforeAnythingRuns() async throws {
        let rig = try await Rig(start: false)
        let model = VersionModel([:])
        let run = { (m: [TeamMember]) in
            try await Team.run("x", members: m, model: model, tools: rig.tools, consent: Gate(allow: []))
        }
        await #expect(throws: TeamError.versions(4)) { try await run(members(3) + members(1)) }
        await #expect(throws: TeamError.versions(0)) { try await run([]) }
        await #expect(throws: TeamError.notEditor(BuiltinAssistants.all[1].name)) {
            try await run([TeamMember(assistant: BuiltinAssistants.all[1])])
        }
        var unsaved = editor
        unsaved.id = ""
        await #expect(throws: TeamError.unsaved(editor.name)) { try await run([TeamMember(assistant: unsaved)]) }
        #expect(await model.requests.isEmpty)
    }

    @Test func teamActorNamesRoundTrip() {
        let a = TeamActor.make(assistant: "a-12ab34cd", round: "r9", index: 2, total: 3)
        #expect(a == "agent:a-12ab34cd/team-r9/2of3")
        #expect(TeamActor.parse(a) == TeamActor.Parts(assistant: "a-12ab34cd", round: "r9", index: 2, total: 3))
        #expect(TeamActor.memoryActor(a) == "agent:a-12ab34cd" && TeamActor.memoryActor("agent:x") == "agent:x")
        #expect(AssistantDefinition.id(ofActor: a)?.id == "a-12ab34cd" && AssistantDefinition.id(ofActor: a)?.review == false)
        for bad in ["agent:x/team-r/4of3", "agent:x/team-r/0of3", "agent:x/team-r/1of0", "agent:x/team-r/0of0", "agent:/team-r/1of1", "agent:x/team-/1of1",
                    "user/team-r/1of1", "agent:x/team-r/1"] {
            #expect(TeamActor.parse(bad) == nil, "\(bad)")
        }
    }

    // MARK: 记忆：三版里挑一版，不算否了另外几版

    /// 组队的一版：在草稿里放一段再提交，回草稿 id。
    func version(_ rig: Rig, _ round: String, _ n: Int, of total: Int, _ clip: String, at start: Ticks? = nil)
        async throws -> Int64 {
        let actor = TeamActor.make(assistant: editor.id, round: round, index: n, total: total)
        _ = try await rig.endpoint.performInDraft(name: "insert_clip",
                                                  params: JSONValue.object(insertArgs(clip, start: start ?? Ticks(n) * second)).data,
                                                  actor: actor)
        guard case .pending(let d) = try await rig.endpoint.propose(actor: actor, title: clip).outcome else { throw TestError("应当待采用") }
        return d
    }

    @Test func choosingOneVersionIsNotARejection() async throws {
        let rig = try await Rig(start: false)
        let ledger = MemoryLedger.at(try scratchDirectory())
        try await ledger.teamStarted("r1", total: 3)
        let v = [try await version(rig, "r1", 1, of: 3, "c1"), try await version(rig, "r1", 2, of: 3, "c2"),
                 try await version(rig, "r1", 3, of: 3, "c3")]
        try await ledger.teamFinished("r1", live: [1, 2, 3])
        _ = try await rig.endpoint.adoptDraft(v[1], actor: "user")
        for d in [v[0], v[2]] { try await rig.endpoint.discardDraft(d, actor: "user") }  // 界面替用户丢兄弟版
        // 同一个助手单独出的草稿被用户丢了：照旧算否决。
        let solo = editor.actor
        _ = try await rig.endpoint.performInDraft(name: "insert_clip", params: JSONValue.object(insertArgs("s", start: 0)).data,
                                                  actor: solo)
        guard case .pending(let s) = try await rig.endpoint.propose(actor: solo, title: "s").outcome else { throw TestError("应当待采用") }
        try await rig.endpoint.discardDraft(s, actor: "user")

        let counts = try await ledger.refresh(rig.endpoint)
        #expect(counts.byActor.keys.sorted() == [solo])  // 组队的归到这个助手，不按轮各记一份
        #expect(counts.total(solo) == Tally(adopted: 1, discarded: 1, notChosen: 2) && counts.total(solo).ratio == 0.5)
        #expect(try teamsKept(ledger).isEmpty)  // 三版都定了，这一轮的小账删掉
    }

    /// 一版还没动第一刀时，用户把交上来的兄弟版全丢了、账本扫过一遍；之后最后一版被采用：前面那几条改记「没被选上」。
    @Test func earlyDiscardsTurnIntoNotChosenWhenALateVersionIsAdopted() async throws {
        let rig = try await Rig(start: false)
        let ledger = MemoryLedger.at(try scratchDirectory())
        try await ledger.teamStarted("r2", total: 3)
        for d in [try await version(rig, "r2", 1, of: 3, "c1"), try await version(rig, "r2", 2, of: 3, "c2")] {
            try await rig.endpoint.discardDraft(d, actor: "user")
        }
        #expect(try await ledger.refresh(rig.endpoint).total(editor.actor) == Tally(discarded: 2))
        #expect(try teamsKept(ledger) == ["r2"])  // 第 3 版还没起草，没定
        let late = try await version(rig, "r2", 3, of: 3, "c3")
        try await ledger.teamFinished("r2", live: [1, 2, 3])
        _ = try await rig.endpoint.adoptDraft(late, actor: "user")
        #expect(try await ledger.refresh(rig.endpoint).total(editor.actor) == Tally(adopted: 1, notChosen: 2))
        #expect(try teamsKept(ledger).isEmpty)

        // 跑完了、只有一版起了草稿：那一版被丢，没有兄弟版被采用，算否决；这一轮随之定完。
        try await ledger.teamStarted("r3", total: 3)
        let only = try await version(rig, "r3", 1, of: 3, "d1")
        try await ledger.teamFinished("r3", live: [1])
        #expect(try teamsKept(ledger) == ["r3"])
        try await rig.endpoint.discardDraft(only, actor: "user")
        #expect(try await ledger.refresh(rig.endpoint).total(editor.actor) == Tally(adopted: 1, discarded: 1, notChosen: 2))
        #expect(try teamsKept(ledger).isEmpty)
    }

    /// 上个进程跑到一半退了（没报跑完）：这个进程第一次读账本时当跑完了，没起草的算定了，这一轮删掉。
    @Test func aRunCutShortByTheLastProcessIsSettled() async throws {
        let rig = try await Rig(start: false)
        let work = try scratchDirectory()
        try FileManager.default.createDirectory(atPath: work + "/agent", withIntermediateDirectories: true)
        let left: JSONValue = ["format": "editing-agent/memory", "version": 1, "journalSeq": 0, "maxDraft": 0, "openDrafts": [],
                               "ignoredComments": [], "counts": [:],
                               "teams": ["r0": ["total": 2, "running": true, "live": [], "settled": [], "adopted": false,
                                                "rejected": [:]]]]
        try left.data.write(to: URL(fileURLWithPath: work + "/agent/memory.json"))
        let ledger = MemoryLedger.at(work)
        _ = try await ledger.refresh(rig.endpoint)
        #expect(try teamsKept(ledger).isEmpty)
    }

    /// 一版的助手自己丢了草稿重来：丢掉的那份不算这一版定了，等重来的那份由用户定。
    @Test func aVersionThatStartsOverIsNotSettledByItsOwnDiscard() async throws {
        let rig = try await Rig(start: false)
        let ledger = MemoryLedger.at(try scratchDirectory())
        try await ledger.teamStarted("r4", total: 2)
        for n in 1...2 {
            let actor = TeamActor.make(assistant: editor.id, round: "r4", index: n, total: 2)
            _ = try await rig.endpoint.performInDraft(name: "insert_clip", params: JSONValue.object(insertArgs("x\(n)",
                                                      start: Ticks(n) * second)).data, actor: actor)
            let first = try #require(await rig.endpoint.openDraft(of: actor))
            try await rig.endpoint.discardDraft(first, actor: actor)
        }
        let again = [try await version(rig, "r4", 1, of: 2, "y1"), try await version(rig, "r4", 2, of: 2, "y2")]
        _ = try await ledger.refresh(rig.endpoint)
        #expect(try teamsKept(ledger) == ["r4"])
        try await ledger.teamFinished("r4", live: [1, 2])
        _ = try await rig.endpoint.adoptDraft(again[0], actor: "user")
        try await rig.endpoint.discardDraft(again[1], actor: "user")
        #expect(try await ledger.refresh(rig.endpoint).total(editor.actor) == Tally(adopted: 1, notChosen: 1))
        #expect(try teamsKept(ledger).isEmpty)

        // 账本看到过开着的第 2 版，之后 Team 收尾把它丢了（没交）：不再等用户，第 1 版被丢后这一轮就定完。
        try await ledger.teamStarted("r5", total: 2)
        let kept = try await version(rig, "r5", 1, of: 2, "z1", at: 5 * second)
        let dropped = TeamActor.make(assistant: editor.id, round: "r5", index: 2, total: 2)
        _ = try await rig.endpoint.performInDraft(name: "insert_clip", params: JSONValue.object(insertArgs("z2",
                                                  start: 6 * second)).data, actor: dropped)
        _ = try await ledger.refresh(rig.endpoint)
        let last = try #require(await rig.endpoint.openDraft(of: dropped))
        try await rig.endpoint.discardDraft(last, actor: dropped)
        try await ledger.teamFinished("r5", live: [1])
        try await rig.endpoint.discardDraft(kept, actor: "user")
        #expect(try await ledger.refresh(rig.endpoint).total(editor.actor) == Tally(adopted: 1, discarded: 1, notChosen: 1))
        #expect(try teamsKept(ledger).isEmpty)
    }

    /// Team 带着账本跑：开跑前报一共几版，跑完报哪几版在等用户。收尾丢掉没交的那版之后、报跑完之前账本正好扫了
    /// 一遍（已经看到它被自己丢了），跑完也不能再把它当成在等用户，不然这一轮永远定不完。
    @Test func teamTellsTheLedgerWhichVersionsAwaitTheUser() async throws {
        let rig = try await Rig(start: false)
        let ledger = MemoryLedger.at(try scratchDirectory())
        let probe = ProbeEndpoint(engine: rig.endpoint)
        let during = Calls()
        probe.afterDiscard {
            _ = try? await ledger.refresh(rig.endpoint)
            during.add((try? teamsKept(ledger))?.joined(separator: ",") ?? "读不了")
        }
        let engine = rig.endpoint
        let model = VersionModel([1: places("c1", at: 0), 2: places("c2", at: second)],
                                 hooks: [2: { _ = try await engine.setAutoAdopt(true, actor: "user") }])
        let result = try await Team.run("放一段", members: members(2), model: model,
                                        tools: AgentTools(endpoint: probe, media: MediaHooks()),
                                        consent: Gate(allow: Set(DataScope.allCases)), ledger: ledger)
        #expect(result.versions.map(\.state) == [.adopted, .notSubmitted])
        #expect(during.list == [result.round])  // 跑完之前这一轮在账本里
        #expect(try teamsKept(ledger).isEmpty)
    }
}

/// 账本文件里还记着的组队轮次。
func teamsKept(_ ledger: MemoryLedger) throws -> [String] {
    let data = try Data(contentsOf: URL(fileURLWithPath: ledger.path))
    return (try JSONValue.parse(data)["teams"]?.objectValue?.keys).map { $0.sorted() } ?? []
}
