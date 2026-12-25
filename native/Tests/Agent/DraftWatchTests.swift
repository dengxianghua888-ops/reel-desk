// 草稿事件在 Agent 这边只订一份（DraftWatch）：按内核的 `touched` 判断要不要重读；账本和收通知的都从这一份收；
// 取消、停掉以后不再收。
import Agent
import Foundation
import Kernel
import Testing

/// 回调里要用、登记完才拿得到的句柄，顺带数第几次被调。
private final class Handle: @unchecked Sendable {
    private let lock = NSLock()
    private var listening: DraftWatch.Listening?
    private var calls = 0
    func set(_ l: DraftWatch.Listening) { lock.withLock { listening = l } }
    func tick() -> Int { lock.withLock { calls += 1; return calls } }
    func cancel() { lock.withLock { listening }?.cancel() }
}

@Suite struct DraftWatchTests {
    @Test func rereadFollowsTheKernel() {
        let opened = DraftChange(draft: 1, kind: .opened, status: .open, actor: "agent:a", seq: 1)
        let proposed = DraftChange(draft: 2, kind: .proposed, status: .pending, actor: "agent:a", seq: 1)
        #expect(DraftWatch.reread(DraftChanges(events: [opened])) == nil)
        #expect(DraftWatch.reread(DraftChanges(events: [opened, proposed])) == DraftReread(drafts: [2]))
        #expect(DraftWatch.reread(DraftChanges(events: [opened], missed: true)) == DraftReread(all: true))
        #expect(DraftReread(all: true).covers(9) && !DraftReread(drafts: [2]).covers(9))
    }

    /// 真工程上，按登记先后：账本、一个在第二批时取消下一个的、被取消的、拿着一个对象的、最后一个。别人刚开的
    /// 草稿不报，提交报；同一批里先被取消的不再调；用户丢了 Agent 的建议，账本当场记上；停掉以后放掉所有回调。
    @Test func listenersHearDecisionsUntilTheyCancel() async throws {
        let rig = try await Rig(start: false)
        let watch = DraftWatch(rig.endpoint)
        _ = MemoryLedger.at(rig.dir).follow(watch, endpoint: rig.endpoint)
        let second = Handle(), heardBySecond = Calls()
        _ = watch.listen { _ in if second.tick() == 2 { second.cancel() } }
        second.set(watch.listen { heardBySecond.add("\($0.drafts.sorted())") })
        var token: Calls? = Calls()
        weak let held = token
        _ = watch.listen { [token] _ in _ = token }
        token = nil
        let (heard, hear) = AsyncStream.makeStream(of: DraftReread.self)
        _ = watch.listen { hear.yield($0) }
        var next = heard.makeAsyncIterator()
        for (clip, actor) in [("x", "agent:b"), ("y", "agent:a")] {  // 草稿 1、2
            _ = try await rig.endpoint.performInDraft(name: "insert_clip", params: JSONValue.object(insertArgs(clip)).data, actor: actor)
        }
        _ = try await rig.endpoint.propose(actor: "agent:a", title: "y")
        let proposed = await next.next()
        try await rig.endpoint.discardDraft(2, actor: "user")
        let discarded = await next.next()
        #expect(proposed == DraftReread(drafts: [2]) && discarded == proposed && heardBySecond.list == ["[2]"])
        #expect(try MemoryLedger.counts(workDirectory: rig.dir)["agent:a", ""].discarded == 1)
        #expect(held != nil)
        watch.stop()
        #expect(held == nil)
    }
}
