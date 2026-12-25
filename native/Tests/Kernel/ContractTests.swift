// 契约：随机命令夹着撤销重做，引擎当场的结果和一个独立的参照模型（自己记差异栈）逐步一致；
// 重开的四种方式结果也完全一样——快照加差异（真正打开工程走的路）、不用快照只重放差异、不用快照
// 重新执行命令、快照加重新执行命令。重新执行时还核对每条产出的差异和日志里存的逐字段一致。
import Foundation
import Kernel
import Testing

@Suite struct ContractTests {
    @Test(arguments: [11, 22, 33] as [UInt64])
    func replayMatchesLiveApplication(seed: UInt64) async throws {
        let path = try scratchDirectory("contract-\(seed)") + "/p.sqlite"
        let count = Load.pick(quick: 120, nightly: 400)
        let every = 37  // 两种次数都不整除，最后会剩一截要重放
        var live = Document()
        var undoStack: [Diff] = []
        var redoStack: [Diff] = []
        let engine = try Engine.open(path, options: StoreOptions(snapshotEvery: every))
        var rng = SplitMix64(seed: seed)
        for _ in 0..<count {
            let seq = await engine.lastSeq + 1
            let step = Workload.step(for: live, seq: seq, canUndo: !undoStack.isEmpty, canRedo: !redoStack.isEmpty,
                                     rng: &rng, maxClips: 120)
            let expected: Diff
            let receipt: Receipt?
            switch step {
            case .command(let command):
                let before = live
                expected = try command.apply(to: &live)
                var undone = live
                try expected.inverted().apply(to: &undone)
                #expect(undone == before, "第 \(seq) 条的反向差异没有还原")
                undoStack.append(expected)
                redoStack.removeAll()
                receipt = try await engine.perform(command, actor: "test")
            case .undo:
                let popped = undoStack.removeLast()
                expected = popped.inverted()
                try expected.apply(to: &live)
                redoStack.append(popped)
                receipt = try await engine.undo(actor: "test")
            case .redo:
                expected = redoStack.removeLast()
                try expected.apply(to: &live)
                undoStack.append(expected)
                receipt = try await engine.redo(actor: "test")
            }
            #expect(receipt == Receipt(seq: seq, diff: String(decoding: try CanonicalJSON.encode(expected), as: UTF8.self)))
            #expect(await engine.document() == live)
        }
        #expect(await engine.waitForSnapshots() == nil)
        await engine.close()
        let tail = count % every
        let ways: [(String, ReplayMode, Bool, Int)] = [
            ("快照加差异", .diff, true, tail),
            ("只重放差异", .diff, false, count),
            ("重新执行命令", .command, false, count),
            ("快照加重新执行命令", .command, true, tail),
        ]
        for (label, mode, useSnapshot, replayed) in ways {
            let (doc, info) = try Engine.rebuild(path, mode: mode, useSnapshot: useSnapshot)
            #expect(doc == live, "\(label)的结果和当场套用的不一致")
            #expect(info.replayed == replayed, "\(label)重放了 \(info.replayed) 条")
        }
        let reopened = try Engine.open(path)
        #expect(await reopened.document() == live)
        #expect(await reopened.lastSeq == Int64(count))
        #expect(await reopened.canUndo == !undoStack.isEmpty)
        #expect(await reopened.canRedo == !redoStack.isEmpty)
        await reopened.close()
    }
}
