// 编辑页跟着工程刷新：主线每提交一次都报（界面的命令、撤销、导入，Agent 的建议并进来，包括拿着前台令牌时
// 排队、松手后才并进来的那条，旧的刷新路径看不到它），带上提交后的素材表（换了文件也看得出）；关工程时跟随
// 结束。真的引擎。
import Foundation
import Kernel
import Testing

@Suite struct DocumentFollowerTests {
    @Test func followsEveryMainlineCommitIncludingQueuedAdoptions() async throws {
        let fg = ForegroundActivity()
        let engine = try Engine.open(try scratchDir().appendingPathComponent("工程.db").path,
                                     options: StoreOptions(foreground: fg))
        let (updates, sink) = AsyncStream.makeStream(of: DocumentFollower.Update.self)
        let follow = DocumentFollower.start(engine) { sink.yield($0) }
        var next = updates.makeAsyncIterator()
        let second = TimeBase.perSecond

        let f = try sample("跟随素材.mov", bytes: 64)
        _ = try await engine.perform(ImportAsset(id: "a", identity: try FileIdentity.read(f.path), media: eightSeconds),
                                     actor: "user")
        var u = try #require(await next.next())
        #expect(u.change.command == "import_asset" && Set(u.assets.keys) == ["a"])

        _ = try await engine.perform(InsertClip(track: "v1", clip: Clip(id: "c", asset: "a", sourceIn: 0,
                                                                         sourceOut: second, start: 0)), actor: "user")
        u = try #require(await next.next())
        #expect(u.change.command == "insert_clip" && u.change.actor == "user" && Set(u.assets.keys) == ["a"])

        // 拿着前台令牌（比如正拖着时间线）时 Agent 的建议排队，松手后才并进来：这一次也报
        _ = try await engine.setAutoAdopt(true, actor: "user")
        u = try #require(await next.next())
        let agent = "agent:测试"
        let token = fg.begin("拖动时间线")
        let params = try JSONSerialization.data(withJSONObject: ["clip": "c", "at": second / 2, "newID": "d"])
        _ = try await engine.performInDraft(name: "split_clip", params: params, actor: agent)
        guard case .pending = try await engine.propose(actor: agent, title: "切一刀").outcome else {
            Issue.record("拿着令牌时建议应当排队")
            return
        }
        token.release()
        u = try #require(await next.next())
        #expect(u.change.command == "adopt_draft" && u.change.actor == "auto:" + agent)
        #expect(await engine.document().clip("d") != nil)

        // 撤销掉这次采用，也报
        _ = try await engine.undo(actor: "user")
        u = try #require(await next.next())
        #expect(u.change.command == "undo" && Set(u.assets.keys) == ["a"])

        // 原片挪了，换文件（relink_asset）：素材 id 没变，素材表变了，编辑页据此重读素材栏
        let before = u.assets
        let moved = f.deletingLastPathComponent().appendingPathComponent("挪过的素材.mov")
        try FileManager.default.copyItem(at: f, to: moved)
        _ = try await engine.perform(RelinkAsset(id: "a", identity: try FileIdentity.read(moved.path)), actor: "user")
        u = try #require(await next.next())
        #expect(u.change.command == "relink_asset" && Set(u.assets.keys) == ["a"] && u.assets != before)

        await engine.close()
        await follow.value // 关工程，流结束，跟随也结束
    }

    /// 素材栏只上最新那份素材表的核对结果：导入 B 后核对还没完就撤销了，B 那次的结果过时，丢掉（Codex #169 P2）。
    @Test func staleMediaListingsAreDropped() throws {
        let f = try sample("素材表.mov", bytes: 64)
        let identity = try FileIdentity.read(f.path)
        let a = ImportAsset(id: "a", identity: identity, media: eightSeconds).asset
        let b = ImportAsset(id: "b", identity: identity, media: eightSeconds).asset
        let onlyA = ["a": a], both = ["a": a, "b": b]

        var listing = AssetListing()
        var got: [Bool] = []
        got.append(listing.finished(onlyA))      // 刚打开：第一份就上屏
        got.append(listing.changed(to: onlyA))   // 素材表没变（剪了一刀）：不重读
        got.append(listing.changed(to: both))    // 导入 B：开始核对 A+B
        got.append(listing.changed(to: onlyA))   // 核对还没完就撤销了：再核对 A
        got.append(listing.finished(both))       // A+B 那次过时，丢掉
        got.append(listing.finished(onlyA))
        #expect(got == [true, false, true, true, false, true])
        // 刚打开时变更流先报了一份，打开时取的那份比它旧：也丢掉
        var opening = AssetListing()
        let early = [opening.changed(to: both), opening.finished(onlyA), opening.finished(both)]
        #expect(early == [true, false, true])
    }

    @Test func reviewChangedFollowsDraftChangesTouched() {
        let ev = { (k: DraftChange.Kind) in DraftChange(draft: 1, kind: k, status: .open, actor: "agent:a", seq: 0) }
        #expect(!DocumentFollower.reviewChanged(DraftChanges(events: [ev(.opened)])))
        #expect(DocumentFollower.reviewChanged(DraftChanges(events: [ev(.opened)], missed: true)))
        for k in [DraftChange.Kind.proposed, .adopted, .discarded, .stale, .rebased] {
            #expect(DocumentFollower.reviewChanged(DraftChanges(events: [ev(.opened), ev(k)])))
            let batch = DraftChanges(events: [ev(.opened), ev(k)])
            #expect(DocumentFollower.reviewChanged(batch) == (batch.touched?.isEmpty != true))
        }
    }

    /// 真的引擎提交成建议、丢掉时，草稿事件流会通知审阅条。
    @Test func draftEventsRefreshTheReviewStripExceptOpening() async throws {
        let engine = try Engine.open(try scratchDir().appendingPathComponent("工程.db").path)
        let (pings, sink) = AsyncStream.makeStream(of: Void.self)
        let follow = DocumentFollower.startDrafts(engine) { sink.yield() }
        var next = pings.makeAsyncIterator()
        let agent = "agent:测试"
        _ = try await engine.performInDraft(name: "set_canvas",
                                            params: try JSONSerialization.data(withJSONObject: ["width": 640, "height": 360]),
                                            actor: agent)
        guard case .pending(let id) = try await engine.propose(actor: agent, title: "改画布").outcome else {
            Issue.record("没开自动采用，提交后应当待审")
            return
        }
        #expect(await next.next() != nil)
        _ = try await engine.discardDraft(id, actor: "user")
        #expect(await next.next() != nil)
        follow.cancel()
        await engine.close()
    }
}
