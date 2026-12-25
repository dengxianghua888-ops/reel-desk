// 编辑会话的草稿：不进日志、每步落盘；采用是一条日志，撤销一步整组回去，两种重放结果一样；基线变了时
// 三条冲突判据；重开时恢复（近的退回基线、远的自动 rebase）；自动采用只有用户能开；老库升格式。
import Foundation
import Kernel
import Testing

private let agent = "agent:a 1.0"

private func draft(_ engine: Engine, _ command: some EditCommand, actor: String = agent) async throws -> DraftReceipt {
    try await engine.performInDraft(name: type(of: command).name, params: CanonicalJSON.encode(command), actor: actor)
}

/// v1 上 a（0–6 秒）、b（6–8 秒），素材 a1 已登记；日志 3 条。
private func base(_ name: String, options: StoreOptions = .init()) async throws -> (Engine, String) {
    let path = try scratchDirectory("draft-" + name) + "/p.sqlite"
    let engine = try Engine.open(path, options: options)
    for command: any EditCommand in [importAsset(), InsertClip(track: "v1", clip: clip("a", start: 0, length: 6 * second)),
                                     InsertClip(track: "v1", clip: clip("b", start: 6 * second, length: 2 * second))] {
        _ = try await engine.perform(command, actor: "user")
    }
    return (engine, path)
}

private func text(_ id: String, track: String = "t1", at start: Ticks) -> AddText {
    AddText(track: track, id: id, start: start, end: start + second, title: Title(text: id, size: 64), x: 500, y: 900)
}

/// 剪掉 a 的 2–4 秒（两刀加波纹删除），再在开头加一段标题。
private func cutAndTitle(_ engine: Engine) async throws {
    _ = try await draft(engine, SplitClip(clip: "a", at: 2 * second, newID: "a2"))
    _ = try await draft(engine, SplitClip(clip: "a2", at: 4 * second, newID: "a3"))
    _ = try await draft(engine, DeleteClip(clip: "a2", ripple: true))
    _ = try await draft(engine, text("x", at: 0))
}

@Suite struct DraftTests {
    @Test func draftStaysOutOfTheJournal() async throws {
        let (engine, path) = try await base("out")
        let before = await engine.document()
        try await cutAndTitle(engine)
        let lastSeq = await engine.lastSeq
        #expect(lastSeq == 3)
        #expect(await engine.document() == before)
        let id = try #require(await engine.openDraft(of: agent))
        let view = try #require(try await engine.draft(id))
        #expect(view.status == .open && view.baseline == 3 && view.steps.map(\.name).last == "add_text")
        #expect(view.document?.clip("a3")?.clip.start == 2 * second && view.document?.clip("x") != nil)
        #expect(try rawInt(path, "SELECT count(*) FROM draft_step WHERE draft = \(id)") == 4)

        let undone = try #require(try await engine.undoInDraft(actor: agent))
        #expect(undone.steps == 3)
        #expect(try await engine.draft(id)?.document?.clip("x") == nil)
        #expect(try await engine.redoInDraft(actor: agent)?.steps == 4)
        #expect(try await engine.draft(id)?.document == view.document)

        try await engine.discardDraft(id, actor: agent)
        #expect(await engine.openDraft(of: agent) == nil)
        #expect(try await engine.draft(id)?.status == .discarded)
        #expect(try rawInt(path, "SELECT count(*) FROM draft_step") == 0)
        await engine.close()
        #expect(try rawInt(path, "SELECT count(*) FROM journal") == 3)
        #expect(try Engine.rebuild(path).0 == before)
    }

    /// 契约：采用是一条日志（执行者是做决定的一方，参数里有起草人和全部步骤），撤销一步整组回去；
    /// 重放差异、重新执行命令（各步重跑、逐字段比对），带不带快照，结果都一样。
    @Test func adoptIsOneEntryAndOneUndo() async throws {
        let (engine, path) = try await base("adopt", options: StoreOptions(snapshotEvery: 2))
        let before = await engine.document()
        try await cutAndTitle(engine)
        let id = try #require(await engine.openDraft(of: agent))
        let drafted = try #require(try await engine.draft(id)?.document)
        #expect(try await engine.propose(actor: agent, title: "剪掉 2–4 秒").outcome == .pending(draft: id))
        #expect(await engine.openDraft(of: agent) == nil)
        guard case .adopted(_, let receipt) = try await engine.adoptDraft(id, actor: "user") else {
            Issue.record("没采用")
            return
        }
        #expect(receipt.seq == 4)
        #expect(await engine.document() == drafted)
        let entry = try #require(try await engine.entries(after: 3, limit: 5).first)
        #expect(entry.name == "adopt_draft" && entry.actor == "user")
        #expect(entry.params.contains(#""author":"agent:a 1.0""#) && entry.params.contains(#""name":"split_clip""#))
        #expect(try await engine.draft(id)?.adoptedSeq == 4)
        #expect(await engine.liveDrafts().isEmpty)
        let top = await engine.undoTop
        #expect(top?.seq == 4 && top?.command == "adopt_draft" && top?.action == "采用建议")

        _ = try await engine.undo(actor: "user")
        #expect(await engine.document() == before)
        #expect(await engine.redoTop?.command == "adopt_draft")
        _ = try await engine.redo(actor: "user")
        #expect(await engine.document() == drafted)
        await engine.close()
        for (mode, snapshot) in [(ReplayMode.diff, true), (.diff, false), (.command, false), (.command, true)] {
            #expect(try Engine.rebuild(path, mode: mode, useSnapshot: snapshot).0 == drafted, "\(mode) \(snapshot)")
        }
    }

    /// 草稿最多 draftMaxSteps 步（常量 500，这里改成 3）：第 3 步放得进，第 4 步报错、草稿不变；撤销后能再放，交上去再开新的。
    @Test func draftStepsAreCapped() async throws {
        #expect(StoreOptions().draftMaxSteps == 500)
        let (engine, path) = try await base("cap", options: StoreOptions(draftMaxSteps: 3))
        for i in 0..<3 { _ = try await draft(engine, text("t\(i)", at: Ticks(i) * second)) }
        let full = try #require(try await engine.draft(1))
        let full3 = KernelError.draftFull(steps: 3)
        #expect(full3.description == "命令不合法：这份草稿已经 3 步，先交上去再开新的")  // 说法和以前一样
        await #expect(throws: full3) { try await draft(engine, text("t3", at: 3 * second)) }
        let after = try #require(try await engine.draft(1))
        #expect(full.steps.count == 3 && after.steps == full.steps && after.document == full.document)
        #expect(try rawInt(path, "SELECT count(*) FROM draft_step") == 3)
        _ = try await engine.undoInDraft(actor: agent)
        #expect(try await draft(engine, text("t3", at: 3 * second)).steps == 3)
        _ = try await engine.propose(actor: agent, title: "三段标题")
        #expect(try await draft(engine, text("u", at: 5 * second)).steps == 1)
        await engine.close()
    }

    /// 一次放好几步：basis 对不上（读完以后撤一步再做一步、步数没变也算；别的作品日志步数一样、草稿一样也算）回 nil；
    /// 有一步不合法、超过上限、一步都没有，都抛错，这几种草稿的文档、步骤、库里的行、能重做的步都不变。放进去的一步
    /// 一行，撤销一次退一步，能重做的清空，重开以后还在、basis 不变。不能撤销的命令放不进草稿。
    @Test func aBatchGoesInWholeOrNotAtAll() async throws {
        let (engine, path) = try await base("batch", options: StoreOptions(draftMaxSteps: 4))
        func batch(_ commands: [any EditCommand], _ basis: String) async throws -> DraftReceipt? {
            try await engine.performInDraft(try commands.map { (name: type(of: $0).name, params: try CanonicalJSON.encode($0)) },
                                            actor: agent, basis: basis)
        }
        let bad = MoveClip(clip: "zz", track: "v1", start: 0)
        let splits: [any EditCommand] = [SplitClip(clip: "a", at: second, newID: "s1"), SplitClip(clip: "s1", at: 2 * second, newID: "s2")]
        let (other, _) = try await base("batch-other")  // 另一个作品，日志也是 3 条
        let start = await engine.projectBasis
        #expect(try await batch([text("p", at: 0)], await other.projectBasis) == nil)
        await #expect(throws: KernelError.self) { try await batch(splits + [bad], start) }
        #expect(await engine.openDraft(of: agent) == nil)
        let opened = try #require(try await batch([text("p", at: 0), text("q", at: second)], start))
        #expect(opened.steps == 2 && opened.baseline == 3)
        let id = opened.draft
        let two = try #require(try await engine.draft(id)).basis
        _ = try await engine.undoInDraft(actor: agent)  // q 能重做
        let one = try #require(try await engine.draft(id))
        _ = try await draft(other, text("p", at: 0))
        let elsewhere = try #require(try await other.draft(id)).basis  // 同 id、同基线、同样一步，只是别的作品
        #expect(try await batch([text("t", at: 2 * second)], elsewhere) == nil)
        await other.close()

        await #expect(throws: KernelError.self) { try await batch(splits + [bad], one.basis) }  // 前两步要倒着改回去
        let four = (0..<4).map { text("f\($0)", at: Ticks(10 + $0) * second) }
        await #expect(throws: KernelError.draftFull(steps: 1)) { try await batch(four, one.basis) }
        await #expect(throws: KernelError.self) { try await batch([], one.basis) }
        #expect(try await batch([text("t", at: 2 * second)], two) == nil)
        let after = try #require(try await engine.draft(id))
        #expect(after.steps == one.steps && after.document == one.document && after.basis == one.basis)
        #expect(try rawInt(path, "SELECT count(*) FROM draft_step") == 1)
        #expect(try await engine.redoInDraft(actor: agent)?.steps == 2)  // 重做的还是 q
        _ = try await engine.undoInDraft(actor: agent)  // q 又能重做；放进去以后就不能了

        let undone = try #require(try await engine.draft(id))
        let three = try #require(try await batch([text("s1", at: 3 * second), text("s2", at: 4 * second)], undone.basis))
        let lastDiff = try await engine.draft(id)?.steps.last?.diff
        #expect(three.draft == id && three.steps == 3 && three.diff == lastDiff)
        #expect(try rawInt(path, "SELECT count(*) FROM draft_step") == 3)
        #expect(try await engine.redoInDraft(actor: agent) == nil)
        #expect(try await engine.undoInDraft(actor: agent)?.steps == 2)
        let kept = try #require(try await engine.draft(id))
        _ = try await engine.undoInDraft(actor: agent)
        _ = try await draft(engine, text("u", at: 6 * second))
        #expect(try await batch([text("v", at: 7 * second)], kept.basis) == nil)  // 步数一样，内容变了

        let now = try #require(try await engine.draft(id))
        await engine.close()
        let reopened = try Engine.open(path)
        let again = try #require(try await reopened.draft(id))
        #expect(again.steps == now.steps && again.document == now.document && again.basis == now.basis)
        await reopened.close()

        // 不能撤销的命令放不进草稿，一步、好几步都一样。
        let marks = try Engine.open(try scratchDirectory("batch-mark") + "/p.sqlite",
                                    options: StoreOptions(registry: CommandRegistry([Mark.self])))
        let notUndoable = KernelError.invalid("test_mark 不能撤销，不能放进草稿")
        await #expect(throws: notUndoable) { try await draft(marks, Mark()) }
        await #expect(throws: notUndoable) {
            try await marks.performInDraft([(name: Mark.name, params: Data("{}".utf8))], actor: agent, basis: await marks.projectBasis)
        }
        #expect(await marks.openDraft(of: agent) == nil)
        await marks.close()
    }

    /// 草稿事件流：开了、提交、丢弃、采用各发一条，顺序对；采用那条的序号就是主线 adopt_draft 那条，主线那条
    /// 先发。写盘失败（旁表上的触发器报错）时不发；关工程时流结束。
    @Test func draftEventsAreSentAfterTheyAreOnDisk() async throws {
        let (engine, path) = try await base("events")
        var events = engine.draftChanges().makeAsyncIterator()
        var main = engine.changes().makeAsyncIterator()
        func lines(_ batch: DraftChanges?) -> [String] {
            #expect(batch?.missed == false)
            return (batch?.events ?? []).map { "\($0.draft) \($0.kind.rawValue) \($0.status.rawValue) \($0.actor) \($0.seq)" }
        }
        _ = try await draft(engine, text("x", at: 0))
        #expect(lines(await events.next()) == ["1 opened open agent:a 1.0 3"])
        _ = try await engine.propose(actor: agent, title: "加标题")
        #expect(lines(await events.next()) == ["1 proposed pending agent:a 1.0 3"])
        try await engine.discardDraft(1, actor: "user")
        #expect(lines(await events.next()) == ["1 discarded discarded user 3"])
        _ = try await draft(engine, text("y", at: 0))
        #expect(lines(await events.next()) == ["2 opened open agent:a 1.0 3"])
        try rawExec(path, "CREATE TRIGGER fail BEFORE UPDATE ON draft BEGIN SELECT RAISE(ABORT, '写盘失败'); END")
        await #expect(throws: (any Error).self) { _ = try await engine.propose(actor: agent, title: "加标题") }
        try rawExec(path, "DROP TRIGGER fail")
        // 失败那次要是发了，会和下一条（别的草稿）一起到
        _ = try await draft(engine, text("z", at: 0), actor: "agent:b")
        #expect(lines(await events.next()) == ["3 opened open agent:b 3"])
        _ = try await engine.propose(actor: agent, title: "加标题")
        #expect(lines(await events.next()) == ["2 proposed pending agent:a 1.0 3"])
        _ = try await engine.adoptDraft(2, actor: "user")
        #expect(await main.next()?.command == "adopt_draft")
        #expect(lines(await events.next()) == ["2 adopted adopted user 4"])
        await engine.close()
        #expect(await events.next() == nil)
    }

    /// 订阅者慢了：同一个草稿只留最新的一条，别的草稿的照发生顺序留着；积压超过上限丢掉最早的，标上 missed。
    @Test func slowDraftSubscribersGetTheLatestPerDraft() async throws {
        let (engine, _) = try await base("events-slow")
        let stream = engine.draftChanges()
        _ = try await draft(engine, text("x", at: 0))
        _ = try await draft(engine, text("y", at: 0), actor: "agent:b")
        _ = try await engine.propose(actor: agent, title: "加标题")
        var events = stream.makeAsyncIterator()
        let batch = await events.next()
        #expect(batch?.events.map { "\($0.draft) \($0.kind.rawValue)" } == ["2 opened", "1 proposed"])
        #expect(batch?.missed == false)
        // 停着不取、Agent 一份接一份开了又丢：只留最新的 limit 条，标上 missed，不随做过的草稿涨
        let more = DraftChanges.limit + 5
        for i in 0..<more {
            _ = try await draft(engine, text("t\(i)", at: 0), actor: "agent:c")
            try await engine.discardDraft(3 + Int64(i), actor: "agent:c")
        }
        let piled = await events.next()
        #expect(piled?.missed == true && piled?.events.count == DraftChanges.limit)
        #expect(piled?.events.last.map { "\($0.draft) \($0.kind.rawValue)" } == "\(2 + more) discarded")
        await engine.close()
    }

    /// 这批事件之后要重读哪些草稿（`touched`）：刚开的不算，空集；提交、采用、丢弃、过期、rebase 各算那一份；
    /// 漏过事件为 nil，全部重读。
    @Test func draftEventsSayWhichDraftsToReread() {
        func batch(_ kinds: [DraftChange.Kind], missed: Bool = false) -> DraftChanges {
            DraftChanges(events: kinds.enumerated().map {
                DraftChange(draft: Int64($0.offset + 1), kind: $0.element, status: .open, actor: agent, seq: 1)
            }, missed: missed)
        }
        #expect(batch([.opened]).touched == [] && batch([.opened, .proposed], missed: true).touched == nil)
        for kind in [DraftChange.Kind.proposed, .adopted, .discarded, .stale, .rebased] {
            #expect(batch([.opened, kind, .opened]).touched == [2])
        }
    }

    /// A：重跑出的差异和草稿里的不一样；a：碰了别人在基线之后改过的片段。用户点采用也拒绝，工程不动。
    @Test func rerunAndTouchedClipsConflict() async throws {
        let (engine, _) = try await base("conflict-a")
        _ = try await draft(engine, DeleteClip(clip: "b", ripple: false))
        let id = try #require(await engine.openDraft(of: agent))
        #expect(try await engine.propose(actor: agent, title: "删 b").outcome == .pending(draft: id))
        _ = try await engine.perform(TrimClip(clip: "b", edge: .outPoint, by: -second, ripple: false), actor: "user")
        let before = await engine.document()
        guard case .conflicts(_, let found) = try await engine.adoptDraft(id, actor: "user") else {
            Issue.record("应当冲突")
            return
        }
        #expect(found.contains { $0.step == 1 && $0.seq == 0 })
        #expect(found.contains { $0.seq == 4 && $0.target == "b" && $0.actor == "user" })
        #expect(await engine.document() == before)
        #expect(await engine.lastSeq == 4)
        #expect(try await engine.draft(id)?.conflicts == found)

        // 用户撤销了那一刀：重跑又对得上了，但 b 在基线之后被碰过，照样冲突。
        _ = try await engine.undo(actor: "user")
        let again = try await engine.rebaseDraft(id, actor: agent)
        #expect(!again.isEmpty && again.allSatisfy { $0.target == "b" && $0.seq > 0 })
    }

    /// b：别人在草稿碰到的位置之前平移了时间线（不分轨道）。不相干的改动不拦：rebase 后草稿里有用户的改动。
    @Test func earlierShiftsConflictButUnrelatedEditsDoNot() async throws {
        let (engine, _) = try await base("conflict-b")
        _ = try await draft(engine, text("x", at: 7 * second))
        _ = try await engine.perform(RippleDelete(start: 0, end: second, tracks: ["v1"], newID: "n"), actor: "user")
        guard case .conflicts(let id, let found) = try await engine.propose(actor: agent, title: "加结尾").outcome else {
            Issue.record("应当冲突")
            return
        }
        #expect(found.count == 1 && found.first?.seq == 4 && found.first?.target == "")
        await #expect(throws: KernelError.self) { _ = try await draft(engine, text("y", at: 0)) }
        try await engine.discardDraft(id, actor: agent)

        let (other, _) = try await base("unrelated")
        _ = try await draft(other, text("x", at: 7 * second))
        _ = try await other.perform(InsertClip(track: "v2", clip: clip("c", start: 100 * second, length: second)),
                                    actor: "user")
        let id2 = try #require(await other.openDraft(of: agent))
        #expect(try await other.rebaseDraft(id2, actor: agent) == [])
        let rebased = try #require(try await other.draft(id2))
        #expect(rebased.baseline == 4 && rebased.document?.clip("c") != nil && rebased.document?.clip("x") != nil)
        #expect(try await other.propose(actor: agent, title: "加结尾").outcome == .pending(draft: id2))
        guard case .adopted = try await other.adoptDraft(id2, actor: "user") else {
            Issue.record("应当采用")
            return
        }
        #expect(await other.document() == rebased.document)
    }

    /// 自动采用：只有用户能开，开着时提交就采用（执行者 auto:<起草人>），重开后还开着。采用只有用户能做，
    /// Agent 只能丢弃自己的草稿；内核自用的两条命令不能按名字提交，也不在命令清单里。
    @Test func autoAdoptIsTheUsersSwitch() async throws {
        let (engine, path) = try await base("auto")
        _ = try await draft(engine, text("x", at: 0))
        let first = try #require(await engine.openDraft(of: agent))
        #expect(try await engine.propose(actor: agent, title: "加标题").outcome == .pending(draft: first))
        for actor in [agent, "auto:" + agent] {
            await #expect(throws: KernelError.self) { _ = try await engine.adoptDraft(first, actor: actor) }
            await #expect(throws: KernelError.self) { _ = try await engine.setAutoAdopt(true, actor: actor) }
        }
        await #expect(throws: KernelError.self) { try await engine.discardDraft(first, actor: "agent:b") }
        try await engine.discardDraft(first, actor: agent)
        for name in ["adopt_draft", "set_auto_adopt"] {
            await #expect(throws: KernelError.unknownCommand(name)) {
                _ = try await engine.perform(name: name, params: Data(#"{"on":true}"#.utf8), actor: "user")
            }
            await #expect(throws: KernelError.unknownCommand(name)) {
                _ = try await engine.performInDraft(name: name, params: Data("{}".utf8), actor: agent)
            }
            #expect(!CommandRegistry.standard.names.contains(name))
        }
        #expect(try await engine.setAutoAdopt(true, actor: "user").seq == 4)
        #expect(await engine.autoAdopt)
        _ = try await draft(engine, DeleteClip(clip: "b", ripple: false))
        guard case .adopted(let id, let receipt) = try await engine.propose(actor: agent, title: "删 b").outcome else {
            Issue.record("应当自动采用")
            return
        }
        #expect(receipt.seq == 5)
        #expect(try await engine.entries(after: 4, limit: 1).first?.actor == "auto:" + agent)
        #expect(await engine.document().clip("b") == nil)
        await engine.close()

        let reopened = try Engine.open(path)
        #expect(await reopened.autoAdopt)
        #expect(try await reopened.draft(id)?.status == .adopted)
        _ = try await reopened.setAutoAdopt(false, actor: "user")
        #expect(await !reopened.autoAdopt)
        _ = try await reopened.undo(actor: "user")  // 设置不进撤销栈，撤的是采用那一条
        #expect(await reopened.document().clip("b") != nil)
        await reopened.close()
        #expect(try Engine.rebuild(path, mode: .command, useSnapshot: false).0 == Engine.rebuild(path).0)
    }

    /// 重开工程：打开的和待审的草稿都在，文档按反向差异退回各自的基线再套各步，和关之前一样。
    @Test func draftsSurviveReopen() async throws {
        let (engine, path) = try await base("reopen")
        try await cutAndTitle(engine)
        let first = try #require(await engine.openDraft(of: agent))
        _ = try await engine.propose(actor: agent, title: "剪掉 2–4 秒")
        _ = try await draft(engine, text("y", track: "t2", at: 0))
        _ = try await engine.perform(InsertClip(track: "v2", clip: clip("c", start: 100 * second, length: second)),
                                     actor: "user")
        _ = try await draft(engine, MoveClip(clip: "c", track: "v2", start: 50 * second), actor: "agent:b")
        let views = await engine.liveDrafts()
        #expect(views.map(\.status) == [.pending, .open, .open] && views.map(\.baseline) == [3, 3, 4])
        await engine.close()

        let reopened = try Engine.open(path)
        let again = await reopened.liveDrafts()
        #expect(again.map(\.id) == views.map(\.id) && again.map(\.status) == views.map(\.status))
        #expect(again.map(\.steps) == views.map(\.steps) && again.map(\.document) == views.map(\.document))
        guard case .adopted = try await reopened.adoptDraft(first, actor: "user") else {
            Issue.record("应当采用")
            return
        }
        await reopened.close()
    }

    /// 基线之后超过 draftFarBehind 步（常量 1000，这里改成 5 省时间）的草稿，打开时先按重跑自动 rebase：
    /// 过了基线挪到最新，没过标过期、不能再加步。
    @Test func farBehindDraftsAreRebasedOnOpen() async throws {
        #expect(StoreOptions().draftFarBehind == 1000)
        let options = StoreOptions(draftFarBehind: 5)
        let (engine, path) = try await base("far", options: options)
        let near = try await draft(engine, text("x", at: 0)).draft
        let stale = try await draft(engine, DeleteClip(clip: "b", ripple: false), actor: "agent:b").draft
        _ = try await engine.perform(TrimClip(clip: "b", edge: .outPoint, by: -second, ripple: false), actor: "user")
        _ = try await engine.perform(InsertClip(track: "v2", clip: clip("c", start: 100 * second, length: second)),
                                     actor: "user")
        for i in 0..<5 {
            _ = try await engine.perform(MoveClip(clip: "c", track: "v2", start: (i % 2 == 0 ? 200 : 100) * second),
                                         actor: "user")
        }
        let last = await engine.lastSeq
        await engine.close()

        let reopened = try Engine.open(path, options: options)
        let x = try #require(try await reopened.draft(near))
        #expect(x.baseline == last && x.conflicts.isEmpty)
        #expect(x.document?.clip("c") != nil && x.document?.clip("x") != nil)
        let b = try #require(try await reopened.draft(stale))
        #expect(b.baseline == 3 && b.conflicts.count == 1 && b.conflicts.first?.seq == 0 && b.document == nil)
        await #expect(throws: KernelError.self) {
            _ = try await draft(reopened, DeleteClip(clip: "a", ripple: false), actor: "agent:b")
        }
        await reopened.close()
    }

    /// clip-v2 的老库打开时逐级升到当前格式（clip-v6）、建好旁表，能起草。
    @Test func clipV2LibraryIsUpgraded() async throws {
        let (engine, path) = try await base("upgrade")
        await engine.close()
        try rawExec(path, "DROP TABLE draft_step; DROP TABLE draft; UPDATE meta SET value = 'clip-v2' WHERE key = 'diff_format'", durable: false)
        let reopened = try Engine.open(path)
        #expect(try rawInt(path, "SELECT count(*) FROM meta WHERE key = 'diff_format' AND value = 'clip-v6'") == 1)
        _ = try await draft(reopened, DeleteClip(clip: "b", ripple: false))
        await reopened.close()
    }

    /// 谁关的草稿（closedBy）：用户丢的、Agent 自己丢的、用户采用的各记各的执行者；开着的为空。clip-v4 升上来
    /// 的老草稿不知道是谁关的，为空；升级后再关的照记。
    @Test func closedByNamesWhoClosedTheDraft() async throws {
        let (engine, path) = try await base("closed-by")
        let other = "agent:b 1.0"
        let byUser = try await draft(engine, DeleteClip(clip: "b", ripple: false)).draft
        _ = try await engine.propose(actor: agent, title: "删 b")
        try await engine.discardDraft(byUser, actor: "user")
        let bySelf = try await draft(engine, SplitClip(clip: "a", at: second, newID: "s"), actor: other).draft
        try await engine.discardDraft(bySelf, actor: other)
        let adopted = try await draft(engine, SplitClip(clip: "a", at: 2 * second, newID: "a2")).draft
        _ = try await engine.propose(actor: agent, title: "切一刀")
        _ = try await engine.adoptDraft(adopted, actor: "user")
        let open = try await draft(engine, DeleteClip(clip: "a2", ripple: false)).draft
        func closers(_ e: Engine, _ ids: [Int64]) async throws -> [String?] {
            var out: [String?] = []
            for id in ids { out.append(try await e.draft(id)?.closedBy) }
            return out
        }
        #expect(try await closers(engine, [byUser, bySelf, adopted, open]) == ["user", other, "user", nil])
        await engine.close()

        try rawExec(path, "ALTER TABLE draft DROP COLUMN closed_by; UPDATE meta SET value = 'clip-v4' WHERE key = 'diff_format'", durable: false)
        let reopened = try Engine.open(path)
        #expect(try await closers(reopened, [byUser, bySelf, adopted]) == [nil, nil, nil])
        try await reopened.discardDraft(open, actor: agent)
        #expect(try await reopened.draft(open)?.closedBy == agent)
        await reopened.close()
    }
}
