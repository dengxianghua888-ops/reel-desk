// 撤销重做：反向差异、各自一条日志、重开后还能接着撤、不能撤销的命令不进栈、撤销链被改坏能发现。
import Foundation
@testable import Kernel
import Testing

/// 不能撤销的测试命令：什么都不改。
struct Mark: EditCommand {
    static let name = "test_mark"
    static let summary = "测试用：不能撤销、什么都不改"
    static let action = "测试标记"
    static let paramsSchema = #"{"type":"object","properties":{}}"#
    static let undoable = false
    func apply(to doc: inout Document) throws -> Diff { Diff() }
}

@Suite struct UndoTests {
    func steps(_ engine: Engine) async throws -> [Document] {
        var states = [await engine.document()]
        for command: any EditCommand in [
            importAsset(),
            InsertClip(track: "v1", clip: clip("a", start: 0, length: 6 * second)),
            InsertClip(track: "v1", clip: clip("b", start: 6 * second, length: 2 * second)),
            SplitClip(clip: "a", at: 2 * second, newID: "a2"),
            DeleteClip(clip: "a2", ripple: true),
        ] {
            _ = try await engine.perform(command, actor: "user")
            states.append(await engine.document())
        }
        return states
    }

    @Test func undoAndRedoWalkBackAndForth() async throws {
        let engine = try Engine.open(try scratchDirectory("undo") + "/p.sqlite")
        let states = try await steps(engine)
        for k in stride(from: states.count - 2, through: 0, by: -1) {
            let r = try #require(try await engine.undo(actor: "user"))
            #expect(await engine.document() == states[k])
            #expect(r.seq == Int64(states.count - 1 + (states.count - 1 - k)))
        }
        #expect(try await engine.undo(actor: "user") == nil)
        #expect(await !engine.canUndo)
        #expect(await engine.canRedo)
        for k in 1..<states.count {
            #expect(try await engine.redo(actor: "user") != nil)
            #expect(await engine.document() == states[k])
        }
        #expect(try await engine.redo(actor: "user") == nil)
        // 撤一步后做新命令：重做栈清空。
        _ = try await engine.undo(actor: "user")
        _ = try await engine.perform(MoveClip(clip: "b", track: "v1", start: 20 * second), actor: "user")
        #expect(await !engine.canRedo)
        let k = states.count - 1
        let names = try await engine.entries(after: Int64(k), limit: 100).map(\.name)
        #expect(names == Array(repeating: "undo", count: k) + Array(repeating: "redo", count: k) + ["undo", "move_clip"])
        await engine.close()
    }

    @Test func undoSurvivesReopenAndSnapshots() async throws {
        let path = try scratchDirectory("undo-reopen") + "/p.sqlite"
        let options = StoreOptions(snapshotEvery: 7)
        let states: [Document]
        do {
            let engine = try Engine.open(path, options: options)
            states = try await steps(engine)
            _ = try await engine.undo(actor: "user")
            _ = try await engine.undo(actor: "user")
            #expect(await engine.waitForSnapshots() == nil)
            await engine.close()
        }
        // 第 7 条（第二次撤销）上有快照，栈顶要从快照里来。
        let engine = try Engine.open(path, options: options)
        #expect(engine.loadInfo.snapshotSeq == 7)
        #expect(await engine.document() == states[3])
        let entry = try #require(try await engine.entries(after: 6, limit: 1).first)
        #expect(entry.name == "undo" && entry.params == #"{"command":"split_clip","of":4}"#)
        _ = try await engine.redo(actor: "user")
        #expect(await engine.document() == states[4])
        _ = try await engine.undo(actor: "user")
        _ = try await engine.undo(actor: "user")
        _ = try await engine.undo(actor: "user")
        #expect(await engine.document() == states[1])
        await engine.close()
        let (replayed, _) = try Engine.rebuild(path, mode: .command, useSnapshot: false)
        #expect(replayed == states[1])
    }

    @Test func nonUndoableCommandStaysOffTheStack() async throws {
        let path = try scratchDirectory("undo-mark") + "/p.sqlite"
        let registry = CommandRegistry([ImportAsset.self, InsertClip.self, Mark.self])
        let engine = try Engine.open(path, options: StoreOptions(registry: registry))
        _ = try await engine.perform(importAsset(), actor: "u")
        _ = try await engine.perform(InsertClip(track: "v1", clip: clip("a", start: 0, length: second)), actor: "u")
        _ = try await engine.undo(actor: "u")
        _ = try await engine.perform(Mark(), actor: "u")
        #expect(await engine.canRedo)  // 不能撤销的命令不清空重做栈
        _ = try await engine.redo(actor: "u")
        _ = try await engine.perform(Mark(), actor: "u")
        let undone = try #require(try await engine.undo(actor: "u"))
        #expect(try await engine.entries(after: undone.seq - 1, limit: 1).first?.params
            == #"{"command":"insert_clip","of":5}"#)
        #expect(try await engine.document() == withAsset())
        await engine.close()
        let (doc, _) = try Engine.rebuild(path, mode: .command, useSnapshot: false, registry: registry)
        #expect(try doc == withAsset())
    }

    @Test func tamperedUndoChainIsDetected() async throws {
        let path = try scratchDirectory("undo-tamper") + "/p.sqlite"
        let engine = try Engine.open(path)
        _ = try await steps(engine)
        _ = try await engine.undo(actor: "user")
        await engine.close()
        try rawExec(path, "UPDATE journal SET params = '{\"of\":2}' WHERE seq = 6", durable: false)
        #expect(throws: KernelError.self) { _ = try Engine.open(path) }
    }

    /// 撤销、重做栈顶：序号、原命令名、中文动作名。撤销过又重做的还原成原命令；不能撤销的命令不动栈顶；
    /// 重开后一样。顺带：改文字一步撤销。
    @Test func stackTopsNameTheStep() async throws {
        let path = try scratchDirectory("tops") + "/p.sqlite"
        var engine = try Engine.open(path)
        let (undo0, redo0) = (await engine.undoTop, await engine.redoTop)
        #expect(undo0 == nil && redo0 == nil)
        _ = try await engine.perform(importAsset(), actor: "user")
        _ = try await engine.perform(AddText(track: "t1", id: "t", start: 0, end: second,
                                             title: Title(text: "开场", size: 64), x: 500, y: 900), actor: "user")
        _ = try await engine.perform(EditText(clip: "t", text: "第一集"), actor: "user")
        #expect(await engine.document().clip("t")?.clip.title?.text == "第一集")
        func tops() async -> [String] {
            [await engine.undoTop, await engine.redoTop].map { $0.map { "\($0.seq) \($0.command) \($0.action)" } ?? "-" }
        }
        #expect(await tops() == ["3 edit_text 修改文字", "-"])
        _ = try await engine.undo(actor: "user")  // 4
        #expect(await engine.document().clip("t")?.clip.title?.text == "开场")
        #expect(await tops() == ["2 add_text 添加文字", "4 edit_text 修改文字"])
        _ = try await engine.redo(actor: "user")  // 5
        _ = try await engine.undo(actor: "user")  // 6
        _ = try await engine.undo(actor: "user")  // 7
        _ = try await engine.perform(Mark(), actor: "user")  // 8，不能撤销
        let expected = ["1 import_asset 导入素材", "7 add_text 添加文字"]
        #expect(await tops() == expected)
        _ = try await engine.redo(actor: "user")  // 9
        #expect(await tops() == ["9 add_text 添加文字", "6 edit_text 修改文字"])
        _ = try await engine.undo(actor: "user")  // 10
        await engine.close()

        engine = try Engine.open(path)
        #expect(await tops() == ["1 import_asset 导入素材", "10 add_text 添加文字"])
        _ = try await engine.redo(actor: "user")  // 11
        #expect(await tops() == ["11 add_text 添加文字", "6 edit_text 修改文字"])
        await engine.close()
    }

    /// 同一步来回撤销、重做 1000 次，重开后算栈顶只读一行：撤销、重做的参数里记着原命令名。
    /// 旧日志里没有这个字段，顺着 of 往回找，结果一样。
    @Test func reopenReadsOneRowForTheTop() async throws {
        let path = try scratchDirectory("tops-many") + "/p.sqlite"
        var engine = try Engine.open(path)
        _ = try await engine.perform(importAsset(), actor: "user")
        _ = try await engine.undo(actor: "user")  // 2
        _ = try await engine.redo(actor: "user")  // 3
        await engine.close()
        // 照第 2、3 条抄出后面 999 对（逐条走引擎要 2000 次落盘，太慢）；打开时重放会逐条核对撤销链。
        try rawExec(path, """
            WITH RECURSIVE n(k) AS (SELECT 2 UNION ALL SELECT k + 1 FROM n WHERE k < 1000)
            INSERT INTO journal(seq, name, params, actor, diff, at, link)
            SELECT 2 * k + j.seq - 2, j.name, json_object('command', 'import_asset', 'of', 2 * k + j.seq - 3),
                   j.actor, j.diff, j.at, j.link
            FROM n, journal j WHERE j.seq IN (2, 3)
            """, durable: false)
        engine = try Engine.open(path)
        #expect(engine.loadInfo.lastSeq == 2001)
        var (top, redo, reads) = (await engine.undoTop, await engine.redoTop, await engine.stackTopReads)
        #expect(top == StackTop(seq: 2001, command: "import_asset", action: "导入素材") && redo == nil)
        #expect(reads == 1)
        await engine.close()
        try rawExec(path, "UPDATE journal SET params = json_remove(params, '$.command') WHERE name IN ('undo', 'redo')", durable: false)
        engine = try Engine.open(path)
        (top, reads) = (await engine.undoTop, await engine.stackTopReads)
        #expect(top?.command == "import_asset" && reads == 2001)
        await engine.close()
    }
}
