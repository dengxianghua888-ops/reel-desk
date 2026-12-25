// SQLite writes on the external disk can take more than five seconds in this suite.
import Agent
import Foundation
import Kernel
import Testing

@MainActor
@Suite struct ThreeVersionsTests {
    nonisolated private func edit(_ index: Int) -> ModelResponse {
        let call = ContentBlock.toolUse(id: "canvas", name: "set_canvas",
                                        input: ["width": .int(Int64(640 + 320 * index)), "height": 360])
        return ModelResponse(content: [call], stopReason: "tool_use")
    }

    private func model(failing: Int? = nil) -> ScriptedModel {
        ScriptedModel([]) { request in
            guard let index = Team.intents.firstIndex(where: { request.system.contains($0) }) else { return nil }
            if index == failing { return ModelResponse(content: [], stopReason: "refusal") }
            return request.messages.count == 1 ? edit(index) : reply("完成")
        }
    }

    private func send(_ pane: AssistantPaneModel, to comparison: ThreeVersions) async throws {
        pane.threeVersions = true
        pane.prompt = "换一种画幅"
        let task = try #require(pane.send(comparison: comparison))
        await task.value
    }

    private func decide(_ comparison: ThreeVersions, queue: EditQueue) async -> Bool {
        await withCheckedContinuation { done in
            comparison.decide(queue, adopt: true) { done.resume(returning: $0) }
        }
    }

    @Test func chooseSecondWithAutoAdoptAndUndoOnce() async throws {
        let rig = try Rig()
        defer { rig.clean() }
        let work = try rig.work("a"), engine = work.engine
        _ = try await engine.perform(SetCanvas(width: 320, height: 360), actor: "user")
        _ = try await engine.setAutoAdopt(true, actor: "user")
        let baseline = await engine.lastSeq
        let service = rig.service(model: model(), ask: { _ in [.projectStructure: .session] })
        let assistant = AssistantPaneModel(service)
        service.attach(work)
        let comparison = ThreeVersions(engine: engine, work: work.id)
        try await send(assistant, to: comparison)

        let candidates = comparison.columns.compactMap(\.reference)
        #expect(candidates.count == 3)
        #expect(await engine.lastSeq == baseline)
        #expect(try await engine.pendingReviewRounds().first?.draftIDs == candidates.map(\.id))
        #expect(await engine.currentReviewItem() == nil)
        let restored = ThreeVersions(engine: engine, work: work.id)
        await restored.restore(at: 0).value
        #expect(restored.columns.compactMap(\.reference) == candidates)
        let second = try #require(restored.preview(1))
        #expect(second.0 == candidates[1].id)
        #expect(await decide(restored, queue: EditQueue(engine: engine)))
        #expect(await engine.lastSeq == baseline + 1)
        #expect(await engine.document().canvas?.width == 960)
        var statuses: [DraftStatus] = []
        for candidate in candidates {
            statuses.append(try #require(try await engine.draft(candidate.id)?.status))
        }
        #expect(statuses == [.discarded, .adopted, .discarded])
        _ = try await engine.undo(actor: "user")
        #expect(await engine.document().canvas?.width == 320)
        await rig.close()
    }

    @Test func failedColumnLeavesTwoPreviewsAndManualAdoption() async throws {
        let rig = try Rig()
        defer { rig.clean() }
        let work = try rig.work("a"), engine = work.engine
        _ = try await engine.setAutoAdopt(true, actor: "user")
        let baseline = await engine.lastSeq
        let service = rig.service(model: model(failing: 1), ask: { _ in [.projectStructure: .session] })
        let assistant = AssistantPaneModel(service)
        service.attach(work)
        let comparison = ThreeVersions(engine: engine, work: work.id)
        try await send(assistant, to: comparison)

        #expect(comparison.columns[1].status.contains("模型拒绝"))
        #expect(comparison.preview(1) == nil)
        let first = try #require(comparison.preview(0))
        let third = try #require(comparison.preview(2))
        #expect(try await engine.draft(first.0)?.document?.canvas?.width == 640)
        #expect(try await engine.draft(third.0)?.document?.canvas?.width == 1280)
        #expect(try await engine.pendingReviewRounds().map { $0.draftIDs.count } == [1, 1])
        #expect(await engine.currentReviewItem() == nil)

        service.attach(nil)
        await engine.close()
        let reopened = try rig.work("a")
        let restored = ThreeVersions(engine: reopened.engine, work: reopened.id)
        await restored.restore(at: 0).value
        #expect(restored.preview(0)?.0 == first.0)
        #expect(restored.preview(1) == nil)
        #expect(restored.preview(2)?.0 == third.0)
        #expect(await decide(restored, queue: EditQueue(engine: reopened.engine)))
        #expect(await reopened.engine.lastSeq == baseline + 1)
        #expect(await reopened.engine.document().canvas?.width == 1280)
        #expect(try await reopened.engine.draft(first.0)?.status == .discarded)
        #expect(try await reopened.engine.draft(third.0)?.status == .adopted)
        await rig.close()
    }

    @Test func staleBasisIsRejectedEvenBeforeTheUIRefreshes() async throws {
        let rig = try Rig()
        defer { rig.clean() }
        let work = try rig.work("a"), engine = work.engine
        let service = rig.service(model: model(failing: 1), ask: { _ in [.projectStructure: .session] })
        let assistant = AssistantPaneModel(service)
        service.attach(work)
        let comparison = ThreeVersions(engine: engine, work: work.id)
        try await send(assistant, to: comparison)
        _ = try #require(comparison.preview(0))
        _ = try await engine.perform(SetCanvas(width: 320, height: 360), actor: "user")
        let seq = await engine.lastSeq
        #expect(await !decide(comparison, queue: EditQueue(engine: engine)))
        #expect(comparison.message == ThreeVersions.staleMessage)
        #expect(await engine.lastSeq == seq)
        #expect(await engine.document().canvas?.width == 320)
        await rig.close()
    }

    @Test func comparisonWithoutRestoredDocumentsCanStillBeDiscarded() async throws {
        let rig = try Rig()
        defer { rig.clean() }
        let work = try rig.work("a")
        let service = rig.service(model: model(), ask: { _ in [.projectStructure: .session] })
        let assistant = AssistantPaneModel(service)
        service.attach(work)
        let comparison = ThreeVersions(engine: work.engine, work: work.id)
        try await send(assistant, to: comparison)
        _ = try await work.engine.perform(SetCanvas(width: 320, height: 360), actor: "user")
        service.attach(nil)
        await work.engine.close()

        let reopened = try rig.work("a", options: .init(draftFarBehind: 0))
        let restored = ThreeVersions(engine: reopened.engine, work: reopened.id)
        await restored.restore(at: 0).value
        #expect(restored.columns.count == 3)
        #expect(restored.columns.allSatisfy { $0.reference == nil })
        #expect(restored.canDiscard)
        let discarded: Bool = await withCheckedContinuation { done in
            restored.decide(EditQueue(engine: reopened.engine), adopt: false) { done.resume(returning: $0) }
        }
        #expect(discarded)
        #expect(try await reopened.engine.pendingReviewRounds().isEmpty)
        #expect(await reopened.engine.liveDrafts().isEmpty)
        await rig.close()
    }

    @Test func oldWorkOrRoundCannotPublishLateThumbnail() async throws {
        let rig = try Rig()
        defer { rig.clean() }
        let work = try rig.work("b")
        let service = rig.service(model: model(), ask: { _ in [.projectStructure: .session] })
        let assistant = AssistantPaneModel(service)
        service.attach(work)
        let comparison = ThreeVersions(engine: work.engine, work: work.id)
        try await send(assistant, to: comparison)
        let current = try #require(comparison.columns[0].key)
        // 重用其余字段，分别验证作品和轮号都是独立的匹配条件。
        for (work, round) in [("a", current.round), (current.work, "old-round")] {
            let old = ComparisonFrameKey(work: work, round: round, basis: current.basis, time: current.time)
            comparison.receive(Data([1]), for: 0, key: old)
            #expect(comparison.columns[0].image == nil)
        }
        comparison.receive(Data([2]), for: 0, key: current)
        #expect(comparison.columns[0].image == Data([2]))
        comparison.clear()
        comparison.receive(Data([1]), for: 0, key: current)
        #expect(comparison.columns.isEmpty)
        await rig.close()
    }

    @Test func stopRejectsLateVersionsAndPreventsMoreRequests() async throws {
        let rig = try Rig()
        defer { rig.clean() }
        let work = try rig.work("a")
        let (starts, started) = AsyncStream<Int>.makeStream()
        let releases = Team.intents.map { _ in Latch() }
        let ordinary = Latch()
        let (ordinaryStarts, ordinaryStarted) = AsyncStream<Void>.makeStream()
        let scripted = ScriptedModel([]) { request in
            guard let index = Team.intents.firstIndex(where: { request.system.contains($0) }) else {
                ordinaryStarted.yield(())
                await ordinary.wait()
                return reply("普通轮的迟到回复")
            }
            started.yield(index)
            await releases[index].wait()
            return edit(index)
        }
        let allowed = PreferenceConsent(preferences: rig.preferences, ask: { _ in [.projectStructure: .always] })
        _ = await allowed.request([.projectStructure])
        let service = rig.service(model: scripted)
        let assistant = AssistantPaneModel(service)
        service.attach(work)
        let comparison = ThreeVersions(engine: work.engine, work: work.id)
        assistant.threeVersions = true
        assistant.prompt = "生成候选"
        let task = try #require(assistant.send(comparison: comparison))
        var waiting = starts.makeAsyncIterator()
        for _ in Team.intents { _ = await waiting.next() }
        #expect(comparison.begin() == nil)
        await #expect(throws: AssistantError.busy) {
            try await service.runThree("再出三版", selection: .clips([]), engine: work.engine)
        }
        assistant.stop()
        #expect(comparison.columns.map(\.status) == ["已取消", "已取消", "已取消"])
        service.clearAlways(.projectStructure)
        for release in releases { await release.open() }
        await task.value
        #expect(await scripted.requests.count == 3)
        #expect(comparison.columns.allSatisfy { $0.status == "已取消" && $0.reference == nil })
        #expect(await work.engine.liveDrafts().isEmpty)

        assistant.threeVersions = false
        assistant.prompt = "继续普通剪辑"
        let later = try #require(assistant.send())
        var ordinaryRequests = ordinaryStarts.makeAsyncIterator()
        _ = await ordinaryRequests.next()
        assistant.stop()
        await ordinary.open()
        await later.value
        #expect(assistant.rows.contains { $0.text == "已停止这一轮" })
        #expect(!assistant.rows.contains { $0.text.contains("迟到回复") })
        await rig.close()
    }
}
