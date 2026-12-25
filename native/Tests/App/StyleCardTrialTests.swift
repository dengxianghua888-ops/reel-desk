import Agent
import Foundation
@testable import Kernel
import Testing

@Suite struct StyleCardTrialTests {
    private func project() async throws -> (String, Engine) {
        let root = try #require(ProcessInfo.processInfo.environment["TMPDIR"])
        let path = root + "/style-" + UUID().uuidString + ".sqlite"
        return (path, try Engine.open(path))
    }

    private func insert(into engine: Engine, audio: Bool = true) async throws {
        let second = TimeBase.perSecond
        let media = MediaInfo(duration: 4 * second, width: 640, height: 360, frameDuration: second / 30,
                              variableFrameRate: false, codec: "", bitDepth: 8, transfer: "", primaries: "",
                              matrix: "", rotation: 0, hasAudio: audio)
        let asset = Asset(id: "asset", path: "/absent.mov", bookmark: Data(), size: 1, modified: 0,
                          fingerprint: "0000000000000000", media: media)
        _ = try await engine.perform(SetCanvas(width: 640, height: 360, frameDuration: .init(value: 1, timescale: 30)),
                                     actor: "user")
        _ = try await engine.perform(ImportAsset(asset: asset), actor: "user")
        _ = try await engine.perform(InsertClip(track: "video", clip: Clip(id: "clip", asset: asset.id, sourceIn: 0,
                                                                          sourceOut: 4 * second, start: 0)), actor: "user")
    }

    @Test func styleTrialPersistsThreeStepsAndRequiresReviewWithAutoAdoptOn() async throws {
        let (path, first) = try await project()
        try await insert(into: first)
        _ = try await first.setAutoAdopt(true, actor: "user")
        let base = await first.currentState()
        let trial = StyleCardTrial(card: try .verticalSpeech(), clipID: "clip", title: "本期重点", basis: base.basis, key: UUID())
        let id = try await first.submitStyleTrial(trial)
        #expect(await first.document() == base.document)
        #expect(await first.lastSeq == base.seq)
        let draft = try #require(await first.draft(id))
        #expect(draft.status == .pending)
        #expect(draft.actor.hasPrefix("user:style-trial:"))
        #expect(draft.steps.map(\.name) == ["set_canvas", "add_text", "set_volume"])
        let original = try #require(await first.reviewRound(trial.key.uuidString))
        #expect(original.state == .pending && original.draftIDs == [id])
        await first.close()

        let engine = try Engine.open(path)
        #expect(try await engine.submitStyleTrial(trial) == id)
        let changed = StyleCardTrial(card: trial.card, clipID: trial.clipID, title: "换一个标题",
                                     basis: trial.basis, key: trial.key)
        await #expect(throws: KernelError.self) { try await engine.submitStyleTrial(changed) }
        #expect(await engine.liveDrafts().map(\.id) == [id])
        #expect(try await engine.reviewRound(trial.key.uuidString) == original)
        let queue = EditQueue(engine: engine)
        let outcome = await withCheckedContinuation { done in
            queue.enqueueReview(id, adopt: true) { done.resume(returning: $0) }
        }
        #expect(outcome == .done)
        let updates = try await engine.entries(after: base.seq, limit: 10)
        #expect(updates.map(\.name) == ["adopt_draft"])
        #expect(updates.map(\.actor) == ["user"])
        let adopted = await engine.document()
        #expect(adopted.canvas?.width == 1080 && adopted.canvas?.height == 1920)
        #expect(adopted.clip("clip")?.clip.volume == 900)
        #expect(adopted.tracks.flatMap(\.clips).compactMap(\.title?.text) == ["本期重点"])
        #expect(try await engine.submitStyleTrial(trial) == id)
        let undo = await withCheckedContinuation { done in
            queue.enqueueUndo(redo: false) { done.resume(returning: $0) }
        }
        #expect(undo == .done)
        #expect(await engine.document() == base.document)
        await queue.closeEngine()
    }

    @Test func styleTrialRejectsStaleBasisAndStaleAdoption() async throws {
        let (_, engine) = try await project()
        try await insert(into: engine)
        let card = try StyleCardV1.verticalSpeech()
        let old = await engine.projectBasis
        _ = try await engine.setAutoAdopt(true, actor: "user")
        let current = await engine.currentState()
        let stale = StyleCardTrial(card: card, clipID: "clip", title: "过期", basis: old, key: UUID())
        do {
            _ = try await engine.submitStyleTrial(stale)
            Issue.record("过期 basis 不得生成建议")
        } catch {
            #expect(error.localizedDescription.contains("重新试做"))
        }
        #expect(await engine.liveDrafts().isEmpty)
        #expect(await engine.lastSeq == current.seq)

        let id = try await engine.submitStyleTrial(.init(card: card, clipID: "clip", title: "新建议", basis: current.basis, key: UUID()))
        _ = try await engine.perform(SetVolume(clip: "clip", volume: 800), actor: "user")
        let edited = await engine.currentState()
        let queue = EditQueue(engine: engine)
        let outcome = await withCheckedContinuation { done in
            queue.enqueueReview(id, adopt: true) { done.resume(returning: $0) }
        }
        #expect(outcome == .failed(StyleCardTrial.stale))
        #expect(await engine.document() == edited.document)
        #expect(await engine.lastSeq == edited.seq)
        let deletedSelection = StyleCardTrial(card: card, clipID: "clip", title: "标题", basis: edited.basis, key: UUID())
        _ = try await engine.perform(DeleteClip(clip: "clip", ripple: false), actor: "user")
        await #expect(throws: StyleCardTrial.Stale.self) { try await engine.submitStyleTrial(deletedSelection) }
        #expect(await engine.liveDrafts().map(\.id) == [id])
        await queue.closeEngine()
    }

    @Test func styleTrialExplainsPreservedVolumeAndDiscardLeavesOriginal() async throws {
        let (_, engine) = try await project()
        try await insert(into: engine)
        _ = try await engine.perform(SetKeyframe(clip: "clip", property: .volume, t: 0, v: 750), actor: "user")
        let base = await engine.currentState()
        let trial = StyleCardTrial(card: try .verticalSpeech(), clipID: "clip", title: "标题", basis: base.basis, key: UUID())
        let id = try await engine.submitStyleTrial(trial)
        let review = try #require(await engine.currentReviewItem()).item
        #expect(review.styleNotes == ["全作品画布改为 1080×1920", "片段已有音量关键帧，保留原音量"])
        #expect(ReviewItems.changes(review).prefix(2).map(\.object) == review.styleNotes)
        #expect(review.styleStart == 0)
        #expect(review.steps.map(\.name) == ["set_canvas", "add_text"])
        let queue = EditQueue(engine: engine)
        let outcome = await withCheckedContinuation { done in
            queue.enqueueReview(id, adopt: false) { done.resume(returning: $0) }
        }
        #expect(outcome == .done)
        #expect(await engine.currentReviewItem() == nil)
        #expect(try await engine.reviewRound(trial.key.uuidString)?.state == .cancelled)
        #expect(try await engine.submitStyleTrial(trial) == id)
        #expect(await engine.document() == base.document)
        #expect(await engine.lastSeq == base.seq)
        await queue.closeEngine()
    }

    @Test func styleTrialExplainsSilentAndEmptySelectionsWithoutDrafts() async throws {
        let (_, engine) = try await project()
        try await insert(into: engine, audio: false)
        let base = await engine.currentState()
        let card = try StyleCardV1.verticalSpeech()
        let trial = StyleCardTrial(card: card, clipID: "clip", title: "标题", basis: base.basis, key: UUID())
        let error = await #expect(throws: MethodError.self) { try await engine.submitStyleTrial(trial) }
        #expect(error?.reason.contains("没有音轨") == true)
        var empty = base.document
        // 内核拒绝插入空片段，单独用空段夹具核对同一入口检查。
        empty.tracks[0].clips[0].sourceOut = 0
        let emptyError = #expect(throws: MethodError.self) {
            try StyleCardTrial.check(card, clipID: "clip", document: empty)
        }
        #expect(emptyError?.reason.contains("片段为空") == true)
        #expect(await engine.liveDrafts().isEmpty)
        await engine.close()
    }
}
