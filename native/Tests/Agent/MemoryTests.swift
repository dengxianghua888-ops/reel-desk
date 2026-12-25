// 记忆第一版：账本从日志、草稿、评审记录里记采用、丢弃、撤回、忽略，只读增量、不重复计；候选不存、不影响助手，
// 用户确认才成为规则；助手库从第 1 版升第 2 版前留底。真引擎加本地假模型，不连网。
import Agent
import Foundation
@testable import Kernel
import Testing

@Suite struct MemoryTests {
    let all = Set(DataScope.allCases)

    func done() -> ModelResponse { ModelResponse(content: [ContentBlock.text("好")], stopReason: "end_turn") }

    func insert(_ id: String, _ clip: String, at start: Ticks) -> ModelResponse {
        ModelResponse(content: [ContentBlock.toolUse(id: id, name: "insert_clip", input: .object(insertArgs(clip, start: start)))],
                      stopReason: "tool_use")
    }

    func comment(_ id: String, rule: String) -> JSONValue {
        ContentBlock.toolUse(id: id, name: "add_review_comment", input: [
            "at": 0, "observation": "看到了", "rule": .string(rule), "confidence": "high", "suggestion": "放一段"])
    }

    /// 角色助手的一条建议：在草稿里放一段再提交，回草稿 id。
    func suggest(_ rig: Rig, _ actor: String, _ clip: String, at start: Ticks) async throws -> Int64 {
        _ = try await rig.endpoint.performInDraft(name: "insert_clip", params: JSONValue.object(insertArgs(clip, start: start)).data,
                                                  actor: actor)
        guard case .pending(let d) = try await rig.endpoint.propose(actor: actor, title: clip).outcome else { throw TestError("应当待采用") }
        return d
    }

    @Test func ledgerCountsEachSignalOnce() async throws {
        let rig = try await Rig(start: false)
        let work = try scratchDirectory()
        let store = ReviewStore(workDirectory: work)
        let ledger = MemoryLedger.at(work)
        let editor = "agent:a-ed"
        // 角色助手：采用两次，撤回、重做、再撤回第二次，撤回、重做第一次；丢弃一次。
        _ = try await rig.endpoint.adoptDraft(try await suggest(rig, editor, "e1", at: 0), actor: "user")
        _ = try await rig.endpoint.adoptDraft(try await suggest(rig, editor, "e2", at: second), actor: "user")
        _ = try await rig.endpoint.undo(actor: "user")  // 撤回 e2
        #expect(try await ledger.refresh(rig.endpoint)[editor, ""] == Tally(adopted: 2, withdrawn: 1))
        _ = try await rig.endpoint.redo(actor: "user")  // e2 又要回来：往回找要读上次扫过的那条撤销
        _ = try await rig.endpoint.undo(actor: "user")  // 再撤回 e2
        _ = try await rig.endpoint.undo(actor: "user")  // 撤回 e1
        _ = try await rig.endpoint.redo(actor: "user")  // e1 又要回来
        try await rig.endpoint.discardDraft(try await suggest(rig, editor, "e3", at: 3 * second), actor: "user")
        let e4 = try await suggest(rig, editor, "e4", at: 4 * second)  // 第一次扫描时还没定，后来采用
        // 评审：四条意见；c1 试做后采用，c2 试做两次、都丢了（第二次试做在扫描前），c3 忽略后又试做（还没定），
        // c4 忽略。
        let qc = try #require(BuiltinAssistants.all.first { $0.id == "builtin.qc" })
        let model = ScriptedModel([
            ModelResponse(content: [comment("r1", rule: "空档"), comment("r2", rule: "空档"), comment("r3", rule: "出画"),
                                    comment("r4", rule: "黑场")], stopReason: "tool_use"), done(),
            insert("t1", "r1", at: 5 * second), done(), insert("t2", "r2", at: 6 * second), done(),
            insert("t2b", "r2b", at: 6 * second), done(), insert("t3", "r3", at: 7 * second), done(),
        ])
        let board = try ReviewBoard(reviewer: qc, model: model, tools: rig.tools, consent: Gate(allow: all),
                                    rules: ["只报把握高的"], store: store)
        _ = try await board.review()
        #expect(await model.requests.allSatisfy { $0.system.contains("用户定的规则（照着做）：\n- 只报把握高的") })
        guard case .pending(let d1) = try await board.trial("c1"), case .pending(let d2) = try await board.trial("c2") else {
            Issue.record("应当待采用")
            return
        }
        #expect(try store.load(board: board.id)?.comments.map(\.draft) == [d1, d2, nil, nil])  // 试做完就存了
        _ = try await rig.endpoint.adoptDraft(d1, actor: "user")
        try await rig.endpoint.discardDraft(d2, actor: "user")
        guard case .pending(let d2b) = try await board.trial("c2") else { Issue.record("应当待采用"); return }
        try await rig.endpoint.discardDraft(d2b, actor: "user")
        try await board.ignore("c3")
        guard case .pending(let d3) = try await board.trial("c3") else { Issue.record("应当待采用"); return }
        try await board.ignore("c4")
        try await board.ignore("c4")  // 再点一次不重复计

        let counts = try await ledger.refresh(rig.endpoint)
        #expect(counts[editor, ""] == Tally(adopted: 2, discarded: 1, withdrawn: 1))
        #expect(counts[board.actor, "空档"] == Tally(adopted: 1, discarded: 2))  // 重试前那个草稿也查得到规则
        #expect(counts[board.actor, "出画"] == Tally() && counts[board.actor, "黑场"] == Tally(ignored: 1))
        #expect(counts.total(editor).ratio == 1.0 / 3)  // 采用了没撤回的 1 ÷ 做过决定的 3
        #expect(try await ledger.refresh(rig.endpoint) == counts)  // 再扫不重复计
        #expect(try MemoryLedger.counts(workDirectory: work) == counts)  // 已落盘
        // 扫描时没定的 d3、e4 后来一个丢了、一个采用了：下次扫到，各记一次，不再挂着。
        try await rig.endpoint.discardDraft(d3, actor: "user")
        _ = try await rig.endpoint.adoptDraft(e4, actor: "user")
        let later = try await ledger.refresh(rig.endpoint)
        #expect(later[board.actor, "出画"] == Tally(discarded: 1) && later[editor, ""].adopted == 3)
        let file = try JSONValue.parse(try Data(contentsOf: URL(fileURLWithPath: ledger.path)))
        #expect(file["openDrafts"] == [] && file["maxDraft"]?.intValue == d3)

        // 评审记录存在作品目录里，恢复后意见和草稿还对得上。
        let saved = try #require(try store.all().first)
        #expect(saved.board == board.id && saved.comments.map(\.drafts) == [[d1], [d2, d2b], [d3], []])
        let restored = try ReviewBoard(record: saved, model: model, tools: rig.tools, consent: Gate(allow: all), store: store)
        #expect(await restored.comment(forDraft: d2)?.id == "c2")
    }

    /// 忽略先记账本再存评审记录：存记录失败了，再点一次能补上，不重复计；从旧记录恢复的板上再忽略也不重复计。
    @Test func ignoreRecoversFromAFailedSave() async throws {
        let rig = try await Rig(start: false)
        let work = try scratchDirectory()
        let store = ReviewStore(workDirectory: work)
        let qc = try #require(BuiltinAssistants.all.first { $0.id == "builtin.qc" })
        let model = ScriptedModel([ModelResponse(content: [comment("r1", rule: "黑场")], stopReason: "tool_use"), done()])
        let board = try ReviewBoard(reviewer: qc, model: model, tools: rig.tools, consent: Gate(allow: all), store: store)
        _ = try await board.review()
        let before = await board.record()
        try FileManager.default.removeItem(atPath: store.directory)
        try Data("挡住评审记录目录".utf8).write(to: URL(fileURLWithPath: store.directory))
        await #expect(throws: MemoryError.self) { try await board.ignore("c1") }
        #expect(try MemoryLedger.counts(workDirectory: work)[board.actor, "黑场"] == Tally(ignored: 1))

        try FileManager.default.removeItem(atPath: store.directory)
        try await board.ignore("c1")
        #expect(try store.load(board: board.id)?.comments.map(\.ignored) == [true])
        let stale = try ReviewBoard(record: before, model: model, tools: rig.tools, consent: Gate(allow: all), store: store)
        try await stale.ignore("c1")
        #expect(try MemoryLedger.counts(workDirectory: work)[board.actor, "黑场"] == Tally(ignored: 1))
    }

    /// 结算评审草稿按指针读一块板。指针缺失时从目录找回这块板并补写指针。
    @Test func ruleLookupReadsOnlyThePointedBoard() async throws {
        let rig = try await Rig(start: false)
        let work = try scratchDirectory()
        let store = ReviewStore(workDirectory: work)
        let ledger = MemoryLedger.at(work)
        let qc = try #require(BuiltinAssistants.all.first { $0.id == "builtin.qc" })
        let model = ScriptedModel([
            ModelResponse(content: [comment("r1", rule: "黑场"), comment("r2", rule: "出画")], stopReason: "tool_use"), done(),
            insert("t1", "r1", at: 0), done(), insert("t2", "r2", at: second), done(),
        ])
        let board = try ReviewBoard(reviewer: qc, model: model, tools: rig.tools, consent: Gate(allow: all), store: store)
        _ = try await board.review()
        guard case .pending(let d1) = try await board.trial("c1"), case .pending(let d2) = try await board.trial("c2") else {
            Issue.record("应当待采用")
            return
        }
        // 排序两端的坏板抓从头或尾开始读的回归，指针板两侧的坏板抓多读相邻板的回归。
        // 核对文件的排序位置，避免坏板挪走后，相邻读取的回归漏过。
        let junk = ["r-!", board.id + "-", board.id + "0", "r-~"]
        for name in junk { try Data("坏".utf8).write(to: URL(fileURLWithPath: store.directory + "/\(name).json")) }
        let names = try FileManager.default.contentsOfDirectory(atPath: store.directory).filter { $0.hasSuffix(".json") }.sorted()
        #expect(names == ["r-!", board.id + "-", board.id, board.id + "0", "r-~"].map { $0 + ".json" })
        #expect(throws: MemoryError.self) { try store.all() }  // 读到坏板就报错
        try await rig.endpoint.discardDraft(d1, actor: "user")
        #expect(try await ledger.refresh(rig.endpoint)[board.actor, "黑场"] == Tally(discarded: 1))

        let pointer = store.directory + "/drafts/\(d2)"
        try FileManager.default.removeItem(atPath: pointer)
        for name in junk { try FileManager.default.removeItem(atPath: store.directory + "/\(name).json") }
        _ = try await rig.endpoint.adoptDraft(d2, actor: "user")
        #expect(try await ledger.refresh(rig.endpoint)[board.actor, "出画"] == Tally(adopted: 1))
        #expect(try String(contentsOfFile: pointer, encoding: .utf8) == board.id)
    }

    /// 提交之前「草稿 → 板」指针和「意见 → 草稿」都已经落盘：开着自动采用时提交就采用，扫描随时可能看到。
    /// 提交没成，意见记着的是没交出去的草稿：再试做当残留丢掉重来，不报「已经试做过」。
    @Test func trialSavesTheLinkBeforeProposing() async throws {
        let rig = try await Rig(start: false)
        let probe = ProbeEndpoint(engine: rig.endpoint)
        let tools = AgentTools(endpoint: probe)
        let store = ReviewStore(workDirectory: try scratchDirectory())
        let qc = try #require(BuiltinAssistants.all.first { $0.id == "builtin.qc" })
        let model = ScriptedModel([ModelResponse(content: [comment("r1", rule: "黑场")], stopReason: "tool_use"), done(),
                                   insert("t1", "r1", at: 0), done(), insert("t1b", "r1", at: 0), done()])
        let board = try ReviewBoard(reviewer: qc, model: model, tools: tools, consent: Gate(allow: all), store: store)
        _ = try await board.review()
        let seen = Calls()
        probe.watch { call in
            guard call.hasPrefix("propose"), let d = try? store.load(board: board.id)?.comments[0].draft else { return }
            seen.add("草稿 \(d) 规则 \((try? store.rule(ofDraft: d)) ?? "没查到")")
        }
        probe.failNextPropose()
        await #expect(throws: TestError.self) { try await board.trial("c1") }
        let leftover = try #require(await board.comments[0].draft)
        guard case .pending(let d) = try await board.trial("c1") else { Issue.record("应当待采用"); return }
        #expect(try await rig.endpoint.draft(leftover)?.status == .discarded && d != leftover)
        #expect(seen.list == ["草稿 \(leftover) 规则 黑场", "草稿 \(d) 规则 黑场"])
        // 板自己清掉的残留不是用户的取舍（closedBy 是评审执行者自己）：不算丢弃。
        let counts = try await MemoryLedger.at(store.workDirectory).refresh(rig.endpoint)
        #expect(counts[board.actor, "黑场"] == Tally())
    }

    /// 只算用户丢的：Agent 丢自己交上来的建议、丢自己没交的草稿（冲突后重来），都不算丢弃。
    @Test func selfDiscardsAreNotUserDecisions() async throws {
        let rig = try await Rig(start: false)
        let editor = "agent:a-ed"
        try await rig.endpoint.discardDraft(try await suggest(rig, editor, "e1", at: 0), actor: "user")
        try await rig.endpoint.discardDraft(try await suggest(rig, editor, "e2", at: second), actor: editor)
        _ = try await rig.endpoint.performInDraft(name: "insert_clip", params: JSONValue.object(insertArgs("e3", start: 0)).data,
                                                  actor: editor)
        try await rig.endpoint.discardDraft(try #require(await rig.endpoint.openDraft(of: editor)), actor: editor)
        let counts = try await MemoryLedger.at(try scratchDirectory()).refresh(rig.endpoint)
        #expect(counts[editor, ""] == Tally(discarded: 1))
    }

    /// 扫描只读上次之后的。前提（一份一直没定的建议，之后采用 100 份）放在内存里（`HistoryEndpoint`），记下账本每次
    /// 扫描读了哪几条日志、哪几份草稿：第二次只读新增的 100 条日志和新草稿，第三次没有新的，只查那份没定的和下一个
    /// id，不随历史涨。
    @Test func scanCostFollowsNewActivityOnly() async throws {
        let history = HistoryEndpoint()
        let ledger = MemoryLedger.at(try scratchDirectory())
        let stuck = history.suggest("agent:a-stuck")
        _ = try await ledger.refresh(history)
        #expect(history.reads() == ["查日志 0", "日志 1", "草稿 \(stuck)", "草稿 \(stuck + 1)"])
        for _ in 0..<100 { history.adopt(history.suggest("agent:a-ed")) }
        let counts = try await ledger.refresh(history)
        #expect(counts["agent:a-ed", ""].adopted == 100)
        let journal: [String] = (2...101).map { "日志 \($0)" }, drafts: [String] = (Int64(0)...101).map { "草稿 \(stuck + $0)" }
        #expect(history.reads() == ["查日志 1"] + journal + drafts)  // 新的 100 条日志；没定的那份，加上新草稿和下一个 id
        _ = try await ledger.refresh(history)
        #expect(history.reads() == ["查日志 101", "草稿 \(stuck)", "草稿 \(stuck + 101)"])
    }

    /// 两个作品的账本加起来出候选；没确认前助手的系统提示不变，确认后才接上；拒绝的不再提；只有用户能确认。
    @Test func candidatesNeedTheUser() async throws {
        let rig = try await Rig(start: false)
        let library = AssistantLibrary(directory: try scratchDirectory(), tools: rig.tools)
        let works = try writeLedgers([
            ["agent:builtin.qc·评审": ["黑场": ["ignored": 3], "出画": ["adopted": 4]], "agent:assistant": ["": ["adopted": 9]]],
            ["agent:builtin.qc·评审": ["黑场": ["discarded": 2]], "agent:builtin.pacing·评审": ["拖沓": ["adopted": 5]]],
        ])
        let totals = try Memory.totals(workDirectories: works)
        #expect(totals["agent:builtin.qc·评审", "黑场"] == Tally(discarded: 2, ignored: 3))
        let found = try Memory.candidates(totals, assistants: library)
        #expect(found.map(\.key) == ["agent:builtin.pacing·评审|拖沓|more", "agent:builtin.qc·评审|黑场|fewer"])
        let qc = try #require(BuiltinAssistants.all.first { $0.id == "builtin.qc" })
        let before = AssistantConfig(definition: qc, rules: try library.memory(of: "builtin.qc").rules).system
        #expect(before == AssistantConfig(definition: qc).system && !FileManager.default.fileExists(atPath: library.path))

        #expect(throws: AssistantLibraryError.notUser("agent:builtin.qc")) { try library.confirmRule(found[1], by: "agent:builtin.qc") }
        try library.confirmRule(found[1], by: "user")
        let rules = try library.memory(of: "builtin.qc").rules
        #expect(rules == [found[1].text] && AssistantConfig(definition: qc, rules: rules).system.contains(found[1].text))
        try library.declineRule(found[0], by: "user")
        #expect(try Memory.candidates(totals, assistants: library).isEmpty)
        let file = try JSONValue.parse(try Data(contentsOf: URL(fileURLWithPath: library.path)))
        #expect(file["version"] == 2)  // 原来没有文件：直接写第 2 版，不用留底
        try library.removeRule(found[1].text, of: "builtin.qc", by: "user")
        #expect(try library.memory(of: "builtin.qc").rules.isEmpty)
    }

    /// 第 1 版的助手库要写进规则：先留底；留底没成就不升级，文件原样。
    @Test func upgradeKeepsABackupFirst() async throws {
        let rig = try await Rig(start: false)
        let dir = try scratchDirectory()
        let library = AssistantLibrary(directory: dir, tools: rig.tools)
        let maker = AssistantMaker(model: ScriptedModel([]), tools: rig.tools, consent: Gate(allow: []))
        try library.confirm(try maker.fromTemplate("builtin.qc", name: "我的质检"), by: "user")
        let v1 = try Data(contentsOf: URL(fileURLWithPath: library.path))
        #expect(try JSONValue.parse(v1)["version"] == 1)  // 没有规则时照旧是第 1 版
        let works = try writeLedgers([["agent:builtin.qc·评审": ["黑场": ["ignored": 5]]]])
        let candidate = try #require(try Memory.candidates(try Memory.totals(workDirectories: works), assistants: library).first)

        try Data("挡住留底目录".utf8).write(to: URL(fileURLWithPath: dir + "/backups"))
        #expect(throws: (any Error).self) { try library.confirmRule(candidate, by: "user") }
        #expect(try Data(contentsOf: URL(fileURLWithPath: library.path)) == v1)

        try FileManager.default.removeItem(atPath: dir + "/backups")
        try library.confirmRule(candidate, by: "user")
        #expect(try JSONValue.parse(try Data(contentsOf: URL(fileURLWithPath: library.path)))["version"] == 2)
        let kept = try FileManager.default.contentsOfDirectory(atPath: dir + "/backups")
        #expect(kept.count == 1 && kept[0].hasPrefix("assistants-v1-"))
        #expect(try Data(contentsOf: URL(fileURLWithPath: dir + "/backups/" + kept[0] + "/assistants.json")) == v1)
        #expect(try library.saved().map(\.name) == ["我的质检"])
    }

    /// 每个作品目录写一份账本文件（只有计数），回这些目录。
    func writeLedgers(_ works: [[String: [String: [String: Int]]]]) throws -> [String] {
        try works.map { counts in
            let dir = try scratchDirectory()
            let json: JSONValue = ["format": "editing-agent/memory", "version": 1, "journalSeq": 0, "maxDraft": 0,
                                   "openDrafts": [], "ignoredComments": [], "counts": .object(counts.mapValues { rules in
                                       .object(rules.mapValues { t in .object(t.mapValues { .int(Int64($0)) }) })
                                   })]
            try FileManager.default.createDirectory(atPath: dir + "/agent", withIntermediateDirectories: true)
            try json.data.write(to: URL(fileURLWithPath: dir + "/agent/memory.json"))
            return dir
        }
    }
}

/// 账本扫描的前提放在内存里：日志、草稿都由这里给，不落盘，造 100 条历史不用等盘。被测的账本照常读、照常落盘写
/// memory.json。记下读了什么：「查日志 <之后>」「日志 <序号>」「草稿 <id>」，按先后。真引擎写出来的格式（adopt_draft
/// 的参数、草稿状态、closedBy）由 ledgerCountsEachSignalOnce 照真引擎核对。
private final class HistoryEndpoint: CommandEndpoint, @unchecked Sendable {
    private let lock = NSLock()
    private var journal = [JournalEntry(seq: 1, name: "import_asset", params: "{}", actor: "user", diff: "{}", at: 0)]
    private var drafts: [Int64: DraftView] = [:]
    private var log: [String] = []

    /// Agent 交上一份建议（待采用），回草稿 id。
    func suggest(_ actor: String) -> Int64 {
        lock.withLock {
            let id = Int64(drafts.count + 1)
            drafts[id] = view(id, actor, .pending)
            return id
        }
    }

    /// 用户采用：日志多一条 adopt_draft，草稿标成已采用。
    func adopt(_ id: Int64) {
        lock.withLock {
            let seq = Int64(journal.count + 1), actor = drafts[id]?.actor ?? ""
            journal.append(JournalEntry(seq: seq, name: "adopt_draft", params: #"{"author":"\#(actor)","draft":\#(id)}"#,
                                        actor: "user", diff: "{}", at: 0))
            drafts[id] = view(id, actor, .adopted, adoptedSeq: seq, closedBy: "user")
        }
    }

    /// 上次取过以后读了什么。
    func reads() -> [String] { lock.withLock { defer { log = [] }; return log } }

    private func view(_ id: Int64, _ actor: String, _ status: DraftStatus, adoptedSeq: Int64 = 0, closedBy: String? = nil) -> DraftView {
        DraftView(id: id, actor: actor, baseline: 1, status: status, title: "", adoptedSeq: adoptedSeq, steps: [], conflicts: [],
                  document: nil, closedBy: closedBy, work: "")
    }

    func entries(after: Int64, limit: Int) async throws -> [JournalEntry] {
        lock.withLock {
            let page = Array(journal.filter { $0.seq > after }.prefix(limit))
            log += ["查日志 \(after)"] + page.map { "日志 \($0.seq)" }
            return page
        }
    }

    func draft(_ id: Int64) async throws -> DraftView? { lock.withLock { log.append("草稿 \(id)"); return drafts[id] } }
    var lastSeq: Int64 { get async { lock.withLock { Int64(journal.count) } } }

    // 账本用不到的。
    var commands: [CommandInfo] { [] }
    var autoAdopt: Bool { get async { false } }
    func currentState() async -> (document: Document, seq: Int64, basis: String) { (Document(), await lastSeq, "") }
    func performInDraft(name: String, params: Data, actor: String, requestKey: String?) async throws -> DraftReceipt { throw TestError("只读") }
    func performInDraft(_ commands: [(name: String, params: Data)], actor: String, basis: String,
                        request: ToolRequest?) async throws -> DraftReceipt? {
        throw TestError("只读")
    }
    func toolReplay(actor: String, key: String, tool: String, arguments: String) async throws -> DraftReceipt? {
        throw TestError("只读")
    }
    func undoInDraft(actor: String, requestKey: String?) async throws -> DraftReceipt? { throw TestError("只读") }
    func redoInDraft(actor: String, requestKey: String?) async throws -> DraftReceipt? { throw TestError("只读") }
    func openDraft(of actor: String) async -> Int64? { nil }
    func liveDrafts() async -> [DraftView] { [] }
    func propose(actor: String, title: String, requestKey: String?) async throws -> ProposeReceipt { throw TestError("只读") }
    func rebaseDraft(_ id: Int64, actor: String) async throws -> [DraftConflict] { throw TestError("只读") }
    func discardDraft(_ id: Int64?, actor: String, request: ToolRequest?) async throws -> DraftReceipt? { throw TestError("只读") }
    func draftChanges() -> AsyncStream<DraftChanges> { AsyncStream { $0.finish() } }
}
