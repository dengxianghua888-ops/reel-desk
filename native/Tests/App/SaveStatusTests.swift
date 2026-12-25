// 保存状态（11 S2）：真的引擎写不进去时顶栏是「保存失败」、文档不变，之后写成一笔就回到「已保存」；内核拒绝
// 什么都没写，顶栏不动。写失败在引擎自己那条 SQLite 连接上造：页数封顶是磁盘满（13），query_only 是只读（8）。
import Agent
import Foundation
@testable import Kernel
import Testing

private extension Engine {
    func sql(_ text: String) throws { try drafts.store.db.exec(text) }
    /// 页数封在现在这么多（SQLite 不会封到已有页数以下），要添页的写就报磁盘满。
    func fillDisk(_ full: Bool) throws { try sql("PRAGMA max_page_count=\(full ? 1 : 1_000_000_000)") }
    func readOnly(_ on: Bool) throws { try sql("PRAGMA query_only=\(on ? "ON" : "OFF")") }
}

private let readOnlyWhy = UIText.notSaved("SQLite 8：attempt to write a readonly database")

/// 300 毫秒的表，手动走：`fire` 才算第几块到了点。
private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [DispatchWorkItem] = []
    @Sendable func add(_ item: DispatchWorkItem) { lock.withLock { items.append(item) } }
    var count: Int { lock.withLock { items.count } }
    func fire(_ n: Int) { lock.withLock { items[n] }.perform() }
}

/// 顶栏每次听到变化时画的字，和这次要不要弹横幅。
private final class Screen: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [String] = []
    func add(_ s: String) { lock.withLock { list.append(s) } }
    var all: [String] { lock.withLock { list } }
}

private struct Bar {
    let engine: Engine
    let queue: EditQueue
    let clock = Clock()
    let screen = Screen()
    var saves: SaveStatus { queue.saves }

    init() throws {
        engine = try Engine.open(try scratchDir("保存状态").appendingPathComponent("工程.db").path)
        let saves = SaveStatus(after: clock.add), screen = screen
        queue = EditQueue(engine: engine, saves: saves)
        saves.observe { [weak saves] in screen.add((saves?.title ?? "") + ($0 == nil ? "" : "+横幅")) }
    }

    func edit(_ intent: TimelineIntent) async -> EditQueue.Outcome {
        await withCheckedContinuation { c in queue.enqueue(intent) { c.resume(returning: $0) } }
    }
    func undo() async -> EditQueue.Outcome {
        await withCheckedContinuation { c in queue.enqueueUndo(redo: false) { c.resume(returning: $0) } }
    }
    func decide(_ id: Int64, adopt: Bool, round: String? = nil) async -> EditQueue.Outcome {
        await withCheckedContinuation { c in queue.enqueueReview(id, adopt: adopt, round: round) { c.resume(returning: $0) } }
    }
    /// 一份待审的建议：把画布改成这么宽。
    func suggest(_ width: Int, by actor: String = "agent:助手") async throws -> Int64 {
        let params = try JSONSerialization.data(withJSONObject: ["width": width, "height": 360])
        _ = try await engine.performInDraft(name: "set_canvas", params: params, actor: actor)
        guard case .pending(let id) = try await engine.propose(actor: actor, title: "画布").outcome else {
            throw KernelError.invalid("没开自动采用，提交后应当待审")
        }
        return id
    }
}

@Suite struct SaveStatusTests {
    /// 磁盘满：这一步没进文档也没进日志，顶栏红；红着时内核拒绝一步，还是红；腾出空间写成一笔就回「已保存」。
    /// 300 毫秒的表没走到，中间没出过「正在保存…」。
    @Test func fullDiskStaysRedUntilAWriteLands() async throws {
        let bar = try Bar()
        #expect(await bar.edit(.addText(at: 0, text: "第一句")) == .done)
        let before = await bar.engine.document(), seq = await bar.engine.lastSeq
        let long = TimelineIntent.addText(at: 0, text: String(repeating: "长", count: 20_000)) // 现有的页放不下
        try await bar.engine.fillDisk(true)
        #expect(await bar.edit(long) == .failed(UIText.diskFull))
        #expect(bar.saves.title == UIText.saveFailed && bar.saves.failure == UIText.diskFull)
        #expect(await bar.engine.document() == before)
        #expect(await bar.engine.lastSeq == seq)
        #expect(await bar.edit(.delete(clip: "没有")) == .dropped(UIText.clipGone))
        #expect(bar.saves.title == UIText.saveFailed)
        try await bar.engine.fillDisk(false)
        #expect(await bar.edit(long) == .done)
        #expect(bar.saves.title == UIText.saved && bar.saves.failure == nil)
        #expect(bar.screen.all == [UIText.saved, UIText.saveFailed + "+横幅", UIText.saveFailed, UIText.saved])
        await bar.queue.closeEngine()
    }

    /// 先败后成，主线程晚到：两笔都落定了通知才送到，拿到的还是第一笔那句话，顶栏已经是「已保存」。
    @Test func aLostStepIsExplainedEvenAfterTheNextOneLands() async throws {
        let bar = try Bar(), saves = bar.saves
        #expect(await bar.edit(.addText(at: 0, text: "第一句")) == .done)
        let main = DispatchQueue(label: "晚到的主线程"), banners = Screen(), landed = Screen()
        saves.observe { lost in main.async { if let lost { banners.add(lost) } } }
        try await bar.engine.fillDisk(true)
        main.suspend()
        for text in [String(repeating: "长", count: 20_000), "短"] {
            bar.queue.enqueue(.addText(at: 0, text: text)) { landed.add("\($0)") }
        }
        await bar.queue.drain()
        main.resume()
        main.sync {}
        #expect(landed.all == ["\(EditQueue.Outcome.failed(UIText.diskFull))", "done"])
        #expect(banners.all == [UIText.diskFull])
        #expect(saves.title == UIText.saved)
        await bar.queue.closeEngine()
    }

    /// 采用、丢掉、三版比较的「都不要」、撤销，写不进去都算保存失败，原样再做一次就成。
    @Test func reviewAndUndoShareTheSameRule() async throws {
        let bar = try Bar()
        let id = try await bar.suggest(640), before = await bar.engine.document()
        try await bar.engine.readOnly(true)
        #expect(await bar.decide(id, adopt: true) == .failed(readOnlyWhy))
        #expect(bar.saves.title == UIText.saveFailed && bar.saves.failure == readOnlyWhy)
        #expect(await bar.decide(id, adopt: false) == .failed(readOnlyWhy))
        let seq = await bar.engine.lastSeq
        let none = await withCheckedContinuation { c in
            bar.queue.enqueueComparison(round: "r", baseline: seq, drafts: [id], chosen: nil, basis: nil) { c.resume(returning: $0) }
        }
        #expect(none == .failed(readOnlyWhy))
        #expect(await bar.engine.document() == before)
        #expect(try await bar.engine.draft(id)?.status == .pending)
        try await bar.engine.readOnly(false)
        #expect(await bar.decide(id, adopt: true) == .done)
        #expect(bar.saves.title == UIText.saved)

        let adopted = await bar.engine.document()
        try await bar.engine.readOnly(true)
        #expect(await bar.undo() == .failed(readOnlyWhy))
        #expect(bar.saves.title == UIText.saveFailed)
        #expect(await bar.engine.document() == adopted)
        try await bar.engine.readOnly(false)
        #expect(await bar.undo() == .done)
        #expect(bar.saves.title == UIText.saved)
        #expect(await bar.engine.document() == before)
        await bar.queue.closeEngine()
    }

    /// 采用组队的一版成了，同一轮另一版没丢掉、是因为写不进去：采用算数，顶栏仍要红。
    @Test func siblingsThatCannotBeDiscardedAlsoCount() async throws {
        let bar = try Bar()
        let round = { (n: Int) in TeamActor.make(assistant: "a-1", round: "r1", index: n, total: 2) }
        let first = try await bar.suggest(640, by: round(1)), other = try await bar.suggest(960, by: round(2))
        try await bar.engine.sql("""
            CREATE TRIGGER deny BEFORE UPDATE ON draft WHEN NEW.id = \(other) AND NEW.status = 'discarded'
            BEGIN SELECT RAISE(ABORT, 'denied'); END
            """)
        #expect(await bar.decide(first, adopt: true, round: "r1") == .partly(UIText.reviewVersionsLeft(1)))
        #expect(await bar.engine.document().canvas?.width == 640)
        #expect(bar.saves.title == UIText.saveFailed)
        await bar.queue.closeEngine()
    }

    /// 内核拒绝、片段不在了、没有可撤销的、建议已经不在：什么都没写，作品还是保存好的。
    @Test func rejectionsLeaveTheBarAlone() async throws {
        let bar = try Bar()
        #expect(await bar.undo() == .done)
        #expect(await bar.edit(.split(clip: "没有", offset: 1)) == .dropped(UIText.clipGone))
        for outcome in [await bar.edit(.addText(at: -TimeBase.perSecond, text: "早于开头")), await bar.decide(99, adopt: true)] {
            guard case .failed(let why) = outcome else { Issue.record("内核应当拒绝：\(outcome)"); continue }
            #expect(!SaveStatus.explains(why)) // 调用方照旧弹自己那条
        }
        #expect(bar.saves.failure == nil && bar.screen.all == Array(repeating: UIText.saved, count: 4))
        await bar.queue.closeEngine()
    }

    /// 一次导入算一笔：登记写不进去是失败，文件不在、已经导入过不是。
    @Test func anImportIsOneWrite() async throws {
        let bar = try Bar()
        let gate = FileGate(label: "素材", callbackQueue: DispatchQueue(label: "测试回调"))
        let good = try sample("好.mov", bytes: 1000)
        let gone = good.deletingLastPathComponent().appendingPathComponent("不在了.mov")
        func run(_ urls: [URL]) async -> WriteResult {
            SaveStatus.result(of: await MediaImport.run(urls, into: bar.engine, gate: gate, probe: { _ in eightSeconds }, onSlow: {}))
        }
        try await bar.engine.readOnly(true)
        #expect(await run([gone, good]) == .unsaved(readOnlyWhy))
        try await bar.engine.readOnly(false)
        #expect(await run([gone]) == .untouched)
        #expect(await run([gone, good]) == .saved)
        #expect(await run([good]) == .untouched)
        await bar.queue.closeEngine()
    }

    /// 每种内核错误归哪边；算保存失败的每一句都认得出是那条横幅。
    @Test func errorsAreSortedByType() {
        for e in [KernelError.invalid("x"), .unknownCommand("x"), .draftFull(steps: 3)] {
            #expect(SaveStatus.message(e) == nil)
            #expect(!SaveStatus.explains(UIText.editFailed("\(e)")))
        }
        #expect(SaveStatus.message(CancellationError()) == nil)
        let lost: [(KernelError, String)] = [
            (.sqlite(code: 13, message: "full"), UIText.diskFull), (.sqlite(code: 5, message: "忙"), UIText.notSaved("SQLite 5：忙")),
            (.io("断了"), UIText.notSaved("读写文件出错：断了")), (.corrupt("x"), UIText.notSavedReopen), (.needsReopen, UIText.notSavedReopen),
        ]
        for (e, said) in lost {
            #expect(SaveStatus.message(e) == said)
            #expect(SaveStatus.explains(said))
        }
        #expect(UIText.notSavedReopen.contains("请重新打开作品"))
    }

    /// 几笔叠着，最后落定的说了算。两笔原因不同时，前一笔的调用方等后一笔也落定了才回来，照样认得出自己那句
    /// 是保存失败，不会再弹「编辑没成」盖住横幅。
    @Test func theLastToLandDecides() {
        let bar = SaveStatus(after: { _ in })
        for _ in 0..<5 { bar.begin() }
        bar.end(.unsaved(UIText.diskFull))
        bar.end(.unsaved(readOnlyWhy))
        #expect(bar.title == UIText.saveFailed && bar.failure == readOnlyWhy)
        #expect(SaveStatus.explains(UIText.diskFull) && SaveStatus.explains(readOnlyWhy))
        bar.end(.saved)
        #expect(bar.title == UIText.saved && bar.failure == nil)
        bar.end(.unsaved(UIText.diskFull))
        bar.end(.untouched)
        #expect(bar.title == UIText.saveFailed && bar.failure == UIText.diskFull)
    }

    /// 第一笔 200 毫秒落定，它的表停掉；接着的第二笔另起一块，写满 300 毫秒就出「正在保存…」。两笔叠着时表从
    /// 第一笔算起。
    @Test func savingShowsOnceThreeHundredMillisecondsPass() throws {
        let clock = Clock(), bar = SaveStatus(after: clock.add)
        bar.begin()
        bar.end(.saved)
        bar.begin()
        try #require(clock.count == 2)
        clock.fire(0)
        #expect(bar.title == UIText.saved)
        clock.fire(1)
        #expect(bar.title == UIText.saving)
        bar.end(.saved)
        #expect(bar.title == UIText.saved)

        bar.begin()
        bar.begin()
        bar.end(.saved)
        try #require(clock.count == 3)
        clock.fire(2)
        #expect(bar.title == UIText.saving)
        bar.end(.untouched)
        #expect(bar.title == UIText.saved)
    }

    /// 关作品：排着的都落定，关了以后来的不记账，表走到点也不会停在「正在保存…」。
    @Test func closingLeavesNothingPending() async throws {
        let bar = try Bar()
        for i in 0..<3 { bar.queue.enqueue(.addText(at: Ticks(i) * TimeBase.perSecond, text: "字")) { _ in } }
        await bar.queue.closeEngine()
        #expect(await bar.edit(.addText(at: 0, text: "晚了")) == .dropped(UIText.workClosed))
        for i in 0..<bar.clock.count { bar.clock.fire(i) }
        #expect(bar.saves.title == UIText.saved)
        #expect(bar.screen.all == Array(repeating: UIText.saved, count: 3))
    }
}
