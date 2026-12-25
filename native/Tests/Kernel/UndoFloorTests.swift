// 撤销底线：到了底线和没得撤一样，原因从那条日志读；设的时候清掉重做栈；只有 user 和 import 能设；
// 重开以后照样在（读 meta，不靠重放）；草稿里的撤销不受影响；不在 Agent 的工具清单里。
import Foundation
import Kernel
import Testing

private func text(_ id: String, at start: Ticks) -> AddText {
    AddText(track: "t1", id: id, start: start, end: start + second, title: Title(text: id, size: 64), x: 500, y: 900)
}

/// 素材 a1，加三段标题 x、y、z，日志 4 条。
private func opened(_ name: String, options: StoreOptions = .init()) async throws -> (Engine, String) {
    let path = try scratchDirectory("floor-" + name) + "/p.sqlite"
    let engine = try Engine.open(path, options: options)
    _ = try await engine.perform(importAsset(), actor: "import")
    for (i, id) in ["x", "y", "z"].enumerated() { _ = try await engine.perform(text(id, at: Ticks(i) * second), actor: "import") }
    return (engine, path)
}

@Suite struct UndoFloorTests {
    /// 到了底线：canUndo、undoTop、undo 都和没得撤一样，文档不动；原因按序号读那一条。底线之后的步照常撤、重做；
    /// 草稿里的撤销不受影响。
    @Test func floorStopsUndoLikeAnEmptyStack() async throws {
        let (engine, _) = try await opened("stop")
        let floor = try await engine.setUndoFloor(reason: "导入旧作品「口播」", actor: "import")
        let atFloor = await engine.document()
        #expect(await engine.undoFloor == floor.seq && floor.seq == 5)
        #expect(await !engine.canUndo)
        #expect(await engine.undoTop == nil)
        #expect(await engine.atUndoFloor)
        #expect(try await engine.undo(actor: "user") == nil)
        #expect(await engine.document() == atFloor)
        #expect(await engine.lastSeq == 5)
        #expect(try await engine.undoFloorReason() == "导入旧作品「口播」")

        _ = try await engine.perform(text("w", at: 3 * second), actor: "user")
        #expect(await engine.canUndo)
        #expect(await !engine.atUndoFloor)
        #expect(try await engine.undo(actor: "user") != nil)
        #expect(await engine.document() == atFloor)
        #expect(try await engine.undo(actor: "user") == nil)
        #expect(try await engine.redo(actor: "user") != nil)
        #expect(await engine.document().clip("w") != nil)

        _ = try await engine.performInDraft(name: "add_text", params: CanonicalJSON.encode(text("d", at: 5 * second)),
                                            actor: "agent:a 1.0")
        #expect(try await engine.undoInDraft(actor: "agent:a 1.0")?.steps == 0)
        await engine.close()
    }

    /// 设底线清掉重做栈：先撤两步再设底线，就重做不出底线以下的步了；重开（重放）以后也一样。
    @Test func floorClearsTheRedoStack() async throws {
        let (engine, path) = try await opened("redo")
        _ = try await engine.undo(actor: "user")
        _ = try await engine.undo(actor: "user")
        let atFloor = await engine.document()
        _ = try await engine.setUndoFloor(reason: "从模板新建", actor: "user")
        #expect(await !engine.canRedo)
        #expect(await engine.redoTop == nil)
        #expect(try await engine.redo(actor: "user") == nil)
        #expect(await engine.document() == atFloor)
        await engine.close()
        let reopened = try Engine.open(path)
        #expect(await !reopened.canRedo)
        #expect(await !reopened.canUndo)
        await reopened.close()
        for mode in [ReplayMode.diff, .command] { #expect(try Engine.rebuild(path, mode: mode, useSnapshot: false).0 == atFloor) }
    }

    /// 只有 user 和 import 能设，agent:、auto:、别的执行者都拒绝，原因不能空；被拒绝时日志不变。不在工具清单里，
    /// 也不能按名字从外面提交。
    @Test func onlyTheUserAndImportSetTheFloor() async throws {
        let (engine, _) = try await opened("actors")
        for actor in ["agent:a 1.0", "auto:agent:a 1.0", "method"] {
            await #expect(throws: KernelError.self) { try await engine.setUndoFloor(reason: "想撤不了", actor: actor) }
        }
        await #expect(throws: KernelError.self) { try await engine.setUndoFloor(reason: " ", actor: "user") }
        #expect(await engine.lastSeq == 4)
        #expect(await engine.undoFloor == 0)
        #expect(await engine.canUndo)
        #expect(!CommandRegistry.standard.names.contains("set_undo_floor"))
        await #expect(throws: KernelError.unknownCommand("set_undo_floor")) {
            try await engine.perform(name: "set_undo_floor", params: Data(#"{"reason":"x"}"#.utf8), actor: "user")
        }
        await engine.close()
    }

    /// 重开以后底线还在：快照在底线之后（每 2 条一份），重放里没有那一条，底线是从 meta 读的。
    @Test func floorSurvivesReopenWithoutReplay() async throws {
        let (engine, path) = try await opened("reopen", options: StoreOptions(snapshotEvery: 2))
        let floor = try await engine.setUndoFloor(reason: "导入旧作品「口播」", actor: "import")
        for (i, id) in ["p", "q", "r"].enumerated() {
            _ = try await engine.perform(text(id, at: (10 + Ticks(i)) * second), actor: "user")
        }
        #expect(await engine.waitForSnapshots() == nil)
        await engine.close()
        let reopened = try Engine.open(path, options: StoreOptions(snapshotEvery: 2))
        #expect(reopened.loadInfo.snapshotSeq > floor.seq)
        #expect(await reopened.undoFloor == floor.seq)
        for _ in 0..<3 { #expect(try await reopened.undo(actor: "user") != nil) }
        #expect(try await reopened.undo(actor: "user") == nil)
        #expect(await reopened.atUndoFloor)
        #expect(try await reopened.undoFloorReason() == "导入旧作品「口播」")
        await reopened.close()
    }
}
