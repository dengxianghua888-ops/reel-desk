// 前台占用计数：令牌放几次只减一次、忘了放自动放；等回到 0 靠唤醒；自动采用在前台占着时排队，空下来按
// 顺序并回、各是一步撤销；用户自己点的不排队；重开后从 0 开始，排着的留着待审。
import Foundation
import Kernel
import Testing

private func draft(_ engine: Engine, _ command: some EditCommand, actor: String) async throws {
    _ = try await engine.performInDraft(name: type(of: command).name, params: CanonicalJSON.encode(command), actor: actor)
}

private func title(_ id: String, at start: Ticks) -> AddText {
    AddText(track: "t1", id: id, start: start, end: start + second, title: Title(text: id, size: 64), x: 500, y: 900)
}

@Suite struct ForegroundTests {
    @Test func tokensCountOnceAndIdleWakes() async throws {
        let fg = ForegroundActivity()
        await fg.idle()  // 0：立刻返回
        let playing = fg.begin("预览播放"), dragging = fg.begin("拖动时间线")
        #expect(fg.count == 2)
        playing.release()
        playing.release()
        #expect(fg.count == 1)
        let woke = Task { await fg.idle(); return fg.count }
        let cancelled = Task { await fg.idle() }
        cancelled.cancel()
        await cancelled.value  // 取消了就不再等
        dragging.release()
        #expect(await woke.value == 0)
        playing.release()
        #expect(fg.count == 0)
        do { _ = fg.begin("导出") }  // 忘了放：令牌一释放就放掉
        #expect(fg.count == 0)
    }

    @Test func autoAdoptQueuesWhileForegroundIsBusy() async throws {
        let path = try scratchDirectory("foreground") + "/p.sqlite"
        var fg = ForegroundActivity()
        var engine = try Engine.open(path, options: StoreOptions(foreground: fg))
        _ = try await engine.perform(importAsset(), actor: "user")
        _ = try await engine.perform(InsertClip(track: "v1", clip: clip("a", start: 0, length: 6 * second)), actor: "user")
        _ = try await engine.perform(title("t", at: 20 * second), actor: "user")  // 先有标题轨，各草稿互不冲突
        _ = try await engine.setAutoAdopt(true, actor: "user")
        let start = await engine.lastSeq
        let playing = fg.begin("预览播放")

        var ids: [Int64] = []
        for (n, actor) in ["agent:a 1.0", "agent:b 1.0", "agent:c 1.0"].enumerated() {
            try await draft(engine, title("x\(n)", at: Int64(n) * 2 * second), actor: actor)
            guard case .pending(let id) = try await engine.propose(actor: actor, title: "加标题 \(n)").outcome else {
                Issue.record("前台占着，自动采用没有排队")
                return
            }
            ids.append(id)
        }
        #expect(await engine.autoAdoptQueue == ids)
        #expect(await engine.lastSeq == start)  // 不落主线
        // 用户自己点的不排队；排着的轮到它时跳过。
        guard case .adopted = try await engine.adoptDraft(ids[2], actor: "user") else {
            Issue.record("用户采用被排队了")
            return
        }

        playing.release()
        await engine.waitForAutoAdopts()
        #expect(await engine.autoAdoptQueue.isEmpty)
        let entries = try await engine.entries(after: start, limit: 10)
        #expect(entries.map(\.actor) == ["user", "auto:agent:a 1.0", "auto:agent:b 1.0"])
        #expect(entries.allSatisfy { $0.name == "adopt_draft" })
        _ = try await engine.undo(actor: "user")  // 一步只撤最后一条
        let doc = await engine.document()
        #expect(doc.clip("x1") == nil && doc.clip("x0") != nil && doc.clip("x2") != nil)

        // 排着队时关掉工程（像强杀，队列只在内存里）：重开后计数从 0 开始，那一条留着待审。
        let again = fg.begin("拖动时间线")
        try await draft(engine, title("x3", at: 8 * second), actor: "agent:a 1.0")
        guard case .pending(let left) = try await engine.propose(actor: "agent:a 1.0", title: "又一条").outcome else {
            Issue.record("前台占着，自动采用没有排队")
            return
        }
        await engine.close()
        again.release()
        fg = ForegroundActivity()
        #expect(fg.count == 0)
        engine = try Engine.open(path, options: StoreOptions(foreground: fg))
        #expect(await engine.autoAdoptQueue.isEmpty)
        #expect(try await engine.draft(left)?.status == .pending)
        try await draft(engine, title("x4", at: 10 * second), actor: "agent:b 1.0")
        guard case .adopted = try await engine.propose(actor: "agent:b 1.0", title: "前台空着").outcome else {
            Issue.record("前台空着，自动采用没有立刻采用")
            return
        }
        await engine.close()
    }
}
