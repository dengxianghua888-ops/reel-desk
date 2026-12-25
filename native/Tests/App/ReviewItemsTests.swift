// 审阅条：同一时间只审最早那份待审的建议，还在起草的不上条；改了什么一步一行（动作是登记表的中文名，对象、
// 位置从差异里读，位置换算到你现在的作品上）；采用、丢掉排进命令链，执行者 user；被你改过的采用不了，处数从
// 冲突里数，只能丢掉。组队出的几版：采用一版，同一轮其余还开着的由 user 丢掉。真的引擎。
import Agent
import Foundation
import Kernel
import Testing

private let second = TimeBase.perSecond

private func decide(_ q: EditQueue, _ id: Int64, adopt: Bool, round: String? = nil) async -> EditQueue.Outcome {
    await withCheckedContinuation { c in q.enqueueReview(id, adopt: adopt, round: round) { c.resume(returning: $0) } }
}

@Suite struct ReviewItemsTests {
    @Test func reviewsTheOldestSuggestionThenAdoptsOrDiscardsAsUser() async throws {
        let engine = try Engine.open(try scratchDir().appendingPathComponent("工程.db").path)
        let f = try sample("审阅素材.mov", bytes: 64)
        _ = try await engine.perform(ImportAsset(id: "a", identity: try FileIdentity.read(f.path), media: eightSeconds),
                                     actor: "user")
        _ = try await engine.perform(InsertClip(track: "v1", clip: Clip(id: "c", asset: "a", sourceIn: 0,
                                                                         sourceOut: 4 * second, start: 0)), actor: "user")
        func step(_ actor: String, _ name: String, _ params: [String: Any]) async throws {
            let data = try JSONSerialization.data(withJSONObject: params)
            _ = try await engine.performInDraft(name: name, params: data, actor: actor)
        }
        let agent = "agent:助手 1"
        try await step(agent, "split_clip", ["clip": "c", "at": second, "newID": "d"])
        try await step(agent, "delete_clip", ["clip": "d", "ripple": true])
        guard case .pending(let first) = try await engine.propose(actor: agent, title: "  切掉中间  ").outcome else {
            Issue.record("没开自动采用，提交后应当待审")
            return
        }
        try await step(agent, "set_transform", ["clip": "c", "x": 250])
        guard case .pending(let later) = try await engine.propose(actor: agent, title: " ").outcome else {
            Issue.record("没开自动采用，提交后应当待审")
            return
        }
        try await step("agent:别人", "set_volume", ["clip": "c", "volume": 500]) // 还在起草，不上条

        var now = try #require(ReviewItems.current(await engine.liveDrafts()))
        #expect(now.item.id == first && now.queued == 1 && now.item.title == "切掉中间" && now.item.author == "助手 1")
        #expect(now.item.steps.count == 2 && now.item.stale == 0)
        #expect(ReviewItems.changes(now.item) == [ReviewChange(at: 0, action: "分割片段", object: "审阅素材.mov"),
                                                  ReviewChange(at: second, action: "删除片段", object: "审阅素材.mov")])

        // 采用第一份：并进工程、执行者 user；轮到第二份（没写标题的叫「Agent 的建议」）
        let queue = EditQueue(engine: engine)
        #expect(await decide(queue, first, adopt: true) == .done)
        #expect(await engine.document().clip("c")?.clip.end == second)
        #expect(try await engine.draft(first)?.closedBy == "user")
        now = try #require(ReviewItems.current(await engine.liveDrafts()))
        #expect(now.item.id == later && now.queued == 0 && now.item.title == UIText.reviewUntitled)
        #expect(ReviewItems.changes(now.item) == [ReviewChange(at: 0, action: "调整画面", object: "审阅素材.mov")])

        // 你删掉了它要改的片段：采用不了（一处），条上转过期；只能丢掉，丢掉的也是 user
        _ = try await engine.perform(DeleteClip(clip: "c", ripple: false), actor: "user")
        #expect(await decide(queue, later, adopt: true) == .failed(UIText.reviewStale(1)))
        #expect(ReviewItems.current(await engine.liveDrafts())?.item.stale == 1)
        #expect(await decide(queue, later, adopt: false) == .done)
        #expect(ReviewItems.current(await engine.liveDrafts())?.item == nil)
        let gone = try #require(try await engine.draft(later))
        #expect(gone.status == .discarded && gone.closedBy == "user")
        await queue.closeEngine()
    }

    /// 后面的步记的是前面的步做完之后的位置：删头（后面的片段前移 1 秒）以后改后面片段的 X，清单上写的是它在你
    /// 现在的作品上的 5 秒，不是草稿里的 4 秒；改画布没有位置；改字的对象写原来的字。喊停就停在那一步。
    @Test func positionsAreOnTheTimelineYouHaveNow() async throws {
        let engine = try Engine.open(try scratchDir().appendingPathComponent("工程.db").path)
        let f = try sample("位置素材.mov", bytes: 64)
        _ = try await engine.perform(ImportAsset(id: "a", identity: try FileIdentity.read(f.path), media: eightSeconds),
                                     actor: "user")
        for (id, start) in [("c", Ticks(0)), ("e", 5 * second)] {
            _ = try await engine.perform(InsertClip(track: "v1", clip: Clip(id: id, asset: "a", sourceIn: 0,
                                                                             sourceOut: second, start: start)), actor: "user")
        }
        _ = try await engine.perform(AddText(track: "t1", id: "txt", start: 6 * second, end: 7 * second,
                                                 title: Title(text: "旧字", size: 80), x: 500, y: 500), actor: "user")
        let agent = "agent:助手"
        for (name, params) in [("delete_clip", ["clip": "c", "ripple": true] as [String: Any]),
                               ("set_canvas", ["width": 640, "height": 360]),
                               ("set_transform", ["clip": "e", "x": 250]),
                               ("edit_text", ["clip": "txt", "text": "新字"])] {
            _ = try await engine.performInDraft(name: name, params: try JSONSerialization.data(withJSONObject: params),
                                                actor: agent)
        }
        _ = try await engine.propose(actor: agent, title: "删头、改画布、挪 X")
        let item = try #require(ReviewItems.current(await engine.liveDrafts())?.item)
        let rows = ReviewItems.changes(item)
        #expect(rows.map(\.at) == [0, nil, 5 * second, 6 * second])
        #expect(rows[3] == ReviewChange(at: 6 * second, action: "修改文字", object: "旧字")) // 改的是哪条字，不列新字
        // 后台算时换了一份建议就喊停：停在哪一步，就只返回前面算出来的
        var asked = 0
        #expect(ReviewItems.changes(item, stop: { asked += 1; return asked > 1 }).map(\.at) == [0])
        await engine.close()
    }

    /// 组队出的三版：条上写第几版、共几版，作者只写助手。采用第 2 版：并进工程，同一轮的第 1 版（待审）、第 3 版
    /// （还在起草）都由 user 丢掉；别的轮、不是组队的建议不动。采用不成（被你改过）的那一轮一版都不丢。
    @Test func adoptingOneVersionDiscardsTheRestOfItsRound() async throws {
        let engine = try Engine.open(try scratchDir().appendingPathComponent("工程.db").path)
        let f = try sample("组队素材.mov", bytes: 64)
        _ = try await engine.perform(ImportAsset(id: "a", identity: try FileIdentity.read(f.path), media: eightSeconds),
                                     actor: "user")
        for (id, start) in [("c", Ticks(0)), ("e", 5 * second)] {
            _ = try await engine.perform(InsertClip(track: "v1", clip: Clip(id: id, asset: "a", sourceIn: 0,
                                                                             sourceOut: second, start: start)), actor: "user")
        }
        func version(_ actor: String, x: Int, clip: String = "c", propose: Bool = true) async throws -> Int64 {
            let params = try JSONSerialization.data(withJSONObject: ["clip": clip, "x": x])
            _ = try await engine.performInDraft(name: "set_transform", params: params, actor: actor)
            if propose, case .pending(let id) = try await engine.propose(actor: actor, title: "X \(x)").outcome { return id }
            return try #require(await engine.liveDrafts().first { $0.actor == actor && $0.status == .open }?.id)
        }
        let round = { (n: Int) in TeamActor.make(assistant: "a-1", round: "r1", index: n, total: 3) }
        let v1 = try await version(round(1), x: 100)
        let v2 = try await version(round(2), x: 200)
        let v3 = try await version(round(3), x: 300, propose: false) // 还在起草
        let other = { (n: Int) in TeamActor.make(assistant: "a-1", round: "r2", index: n, total: 2) }
        let w1 = try await version(other(1), x: 400, clip: "e"), w2 = try await version(other(2), x: 450, clip: "e")
        let plain = try await version("agent:助手", x: 600)

        let item = ReviewItems.item(try #require(await engine.liveDrafts().first { $0.id == v2 }))
        #expect(item.isVersion && item.author == "a-1" && item.team?.index == 2 && item.team?.round == "r1")
        #expect(ReviewItems.siblings(round: "r1", except: v2, in: await engine.liveDrafts()) == [v1, v3])

        let queue = EditQueue(engine: engine)
        _ = try await engine.perform(DeleteClip(clip: "e", ripple: false), actor: "user")
        #expect(await decide(queue, w1, adopt: true, round: "r2") == .failed(UIText.reviewStale(1)))
        #expect(await decide(queue, v2, adopt: true, round: "r1") == .done)
        let adopted = try #require(try await engine.draft(v2))
        #expect(adopted.status == .adopted && adopted.closedBy == "user")
        for id in [v1, v3] {
            let d = try #require(try await engine.draft(id))
            #expect(d.status == .discarded && d.closedBy == "user")
        }
        #expect(Set(await engine.liveDrafts().map(\.id)) == [w1, w2, plain])
        await queue.closeEngine()
    }
}
