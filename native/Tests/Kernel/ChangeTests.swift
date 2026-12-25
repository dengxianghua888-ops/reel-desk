// 变更流：两个订阅者都收到、草稿里的改动不发；慢订阅者积压时只留最新一条（并成一条、时间段取并集）；
// 流退出自动注销、关工程时结束；排队的自动采用一轮一条、中途又占前台就停、用户命令不排在后面（#161 评审）。
import Foundation
@testable import Kernel
import Testing

private let user = "user"

private func draft(_ engine: Engine, _ command: some EditCommand, actor: String) async throws {
    _ = try await engine.performInDraft(name: type(of: command).name, params: CanonicalJSON.encode(command), actor: actor)
}

private func title(_ id: String, at start: Ticks) -> AddText {
    AddText(track: "t1", id: id, start: start, end: start + second, title: Title(text: id, size: 64), x: 500, y: 900)
}

/// 测试里拿着的令牌（探针在引擎的队列上存，测试里放）。
private final class Held: @unchecked Sendable {
    private let lock = NSLock()
    private var token: ForegroundActivity.Token?
    func take(_ fg: ForegroundActivity) { lock.withLock { if token == nil { token = fg.begin("拖动时间线") } } }
    func release() { lock.withLock { token }?.release() }
}

@Suite struct ChangeTests {
    @Test func everySubscriberHearsEachCommit() async throws {
        let engine = try Engine.open(try scratchDirectory("changes") + "/p.sqlite")
        var a = engine.changes().makeAsyncIterator(), b = engine.changes().makeAsyncIterator()
        func next() async -> [EngineChange?] { [await a.next(), await b.next()] }
        // 没并过的每条都带着牵动的转场窗口；这里没有转场，都是空的。
        func change(_ seq: Int64, _ command: String, _ range: Range<Ticks>?, actor: String = user) -> [EngineChange?] {
            Array(repeating: EngineChange(first: seq, seq: seq, command: command, actor: actor, range: range, windows: .empty),
                  count: 2)
        }
        _ = try await engine.perform(importAsset(), actor: user)
        #expect(await next() == change(1, "import_asset", 0..<0))  // 只登记素材，时间线没变
        _ = try await engine.perform(InsertClip(track: "v1", clip: clip("a", start: 0, length: 6 * second)), actor: user)
        #expect(await next() == change(2, "insert_clip", 0..<Ticks.max))  // 第一个带画面的片段顺带定画布：整条
        try await draft(engine, title("x", at: 8 * second), actor: "agent:a 1.0")  // 草稿不发
        _ = try await engine.perform(InsertClip(track: "v1", clip: clip("b", start: 6 * second, length: second)), actor: user)
        #expect(await next() == change(3, "insert_clip", 6 * second..<7 * second))
        _ = try await engine.undo(actor: user)
        #expect(await next() == change(4, "undo", 6 * second..<7 * second))
        _ = try await engine.redo(actor: user)
        #expect(await next() == change(5, "redo", 6 * second..<7 * second))
        _ = try await engine.perform(DeleteClip(clip: "a", ripple: true), actor: user)
        #expect(await next() == change(6, "delete_clip", 0..<Ticks.max))  // b 平移过：到结尾

        await engine.close()
        #expect(await next() == [nil, nil])  // 关工程，流结束
        #expect(engine.changeSubscribers == 0)
    }

    /// 积压 1000 次提交：缓冲里始终只有一条，取出来是最新的序号，覆盖全部 1000 条，时间段是并集。
    /// 直接打在订阅名单上（1000 次落盘要十几秒，快测放不下）；走引擎的真提交见下面那段。
    @Test func slowSubscriberKeepsOnlyTheNewest() async throws {
        let feed = ChangeFeed()
        let stream = feed.subscribe()
        for seq in Int64(1)...1000 {
            let start = (seq % 7) * second
            feed.publish(EngineChange(first: seq, seq: seq, command: "move_clip", actor: user, range: start..<start + second))
        }
        feed.finish()
        var got: [EngineChange] = []
        for await change in stream { got.append(change) }
        #expect(got == [EngineChange(first: 1, seq: 1000, command: "move_clip", actor: user, range: 0..<7 * second)])

        let engine = try Engine.open(try scratchDirectory("changes-slow") + "/p.sqlite")
        var slow = engine.changes().makeAsyncIterator()
        _ = try await engine.perform(importAsset(), actor: user)
        for k in 0..<5 {
            _ = try await engine.perform(InsertClip(track: "v1", clip: clip("c\(k)", start: Int64(k) * second, length: second)),
                                         actor: user)
        }
        let merged = await slow.next()
        // 第一条插入顺带定了画布，并集是整条。
        #expect(merged == EngineChange(first: 1, seq: 6, command: "insert_clip", actor: user, range: 0..<Ticks.max))

        // 订阅者退出（任务取消）就注销。
        let gone = Task { for await _ in engine.changes() {} }
        gone.cancel()
        await gone.value
        #expect(engine.changeSubscribers == 1)
        await engine.close()
    }

    /// #161 Codex P2：排了 3 条，放掉令牌后第 1 条并进，马上又占前台：后 2 条停下，用户这时的命令照常落在
    /// 第 1 条后面；空下来后 2 条按顺序并进，每条都发变更。
    @Test func queuedAutoAdoptsYieldOneAtATime() async throws {
        let fg = ForegroundActivity(), held = Held()
        var options = StoreOptions(foreground: fg)
        options.autoAdoptProbe = { held.take(fg) }  // 第 1 条并进后、看下一条之前又占前台
        let engine = try Engine.open(try scratchDirectory("changes-yield") + "/p.sqlite", options: options)
        _ = try await engine.perform(importAsset(), actor: user)
        _ = try await engine.perform(title("t", at: 20 * second), actor: user)
        _ = try await engine.setAutoAdopt(true, actor: user)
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
        let start = await engine.lastSeq
        var changes = engine.changes().makeAsyncIterator()

        playing.release()
        let first = await changes.next()
        #expect(first?.seq == start + 1 && first?.actor == "auto:agent:a 1.0" && first?.command == "adopt_draft")
        let mine = try await engine.perform(title("u", at: 12 * second), actor: user)
        #expect(mine.seq == start + 2, "用户的命令排在了剩下的自动采用后面")
        #expect(await engine.autoAdoptQueue == Array(ids.dropFirst()))

        held.release()
        var covered: [Int64] = []
        while covered.last != start + 4, let change = await changes.next() {
            covered += Array(change.first...change.seq)
        }
        #expect(covered == [start + 2, start + 3, start + 4])
        let entries = try await engine.entries(after: start, limit: 10)
        #expect(entries.map(\.actor) == ["auto:agent:a 1.0", user, "auto:agent:b 1.0", "auto:agent:c 1.0"])
        await engine.close()
    }
}
