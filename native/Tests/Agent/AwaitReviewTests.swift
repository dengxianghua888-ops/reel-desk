@testable import Agent
import Foundation
import Kernel
import Testing

@Suite struct AwaitReviewTests {
    private let actor = Assistant.actorName

    private func pending(_ tools: AgentTools, _ name: String = "draft-clip", start: Ticks = 0) async throws -> Int64 {
        let step = try #require(await tools.call("insert_clip", arguments: insertArgs(name, start: start), actor: actor))
        try #require(!step.isError, "\(step.content)")
        let reply = try #require(await tools.call("propose", arguments: ["title": "剪一段"], actor: actor))
        #expect(reply.structured?["status"] == "pending")
        #expect(reply.structured?["draft"] == step.structured?["draft"])
        return try #require(reply.structured?["draft"]?.intValue)
    }

    @Test(arguments: ["adopted", "discarded", "stale"])
    func wakesAndReadsTheSavedOutcome(_ expected: String) async throws {
        let rig = try await Rig(start: false)
        let (reads, signal) = AsyncStream<DraftStatus?>.makeStream()
        let (clock, deadline) = AsyncStream<Void>.makeStream()
        defer { deadline.finish() }
        let review = DraftReview(rig.endpoint, sleep: { _ in for await _ in clock {} }) { id in
            let view = try await rig.endpoint.draft(id)
            signal.yield(view?.status)
            return view
        }
        let tools = AgentTools(endpoint: rig.endpoint, draftReview: { review })
        let id = try await pending(tools)
        let waiting = Task { await tools.call("await_review", arguments: ["max_wait_seconds": 3], actor: actor) }
        var started = reads.makeAsyncIterator()
        #expect(await started.next() == .some(.pending))
        switch expected {
        case "adopted":
            _ = try await rig.endpoint.adoptDraft(id, actor: "user")
        case "discarded":
            try await rig.endpoint.discardDraft(id, actor: "user")
        default:
            let clip = Clip(id: "draft-clip", asset: "a1", sourceIn: 0, sourceOut: second, start: second)
            _ = try await rig.endpoint.perform(InsertClip(track: "v1", clip: clip), actor: "user")
            guard case .conflicts = try await rig.endpoint.adoptDraft(id, actor: "user") else {
                throw TestError("建议应标为过期")
            }
        }
        let result = try #require(await waiting.value?.structured)
        #expect(result["status"]?.stringValue == expected)
        #expect(result["draft"] == .int(id))
        if expected == "adopted" { #expect(result["seq"] == .int(await rig.endpoint.lastSeq)) }
        // 结果早已落盘时只需初读，也可用显式 id 等较早的建议。
        _ = try await pending(tools, "newer", start: 2 * second)
        #expect(await tools.call("await_review", arguments: ["draft": .int(id)], actor: actor)?.structured == result)
        await rig.endpoint.close()
    }

    @Test func timeoutDoesNotPollOrMutateAndUsersCanEdit() async throws {
        let rig = try await Rig(start: false)
        let (reads, signal) = AsyncStream<Void>.makeStream()
        let (clock, deadline) = AsyncStream<Void>.makeStream()
        defer { deadline.finish() }
        let count = DraftReadCount()
        let review = DraftReview(rig.endpoint, sleep: { _ in for await _ in clock {} }) { id in
            await count.increment()
            let view = try await rig.endpoint.draft(id)
            signal.yield(())
            return view
        }
        let tools = AgentTools(endpoint: rig.endpoint, draftReview: { review })
        let id = try await pending(tools)
        let before = try await rig.endpoint.draft(id)
        let seq = await rig.endpoint.lastSeq
        let waiting = Task { await tools.call("await_review", arguments: ["max_wait_seconds": 1], actor: actor) }
        var started = reads.makeAsyncIterator()
        _ = await started.next()
        let clip = Clip(id: "user-clip", asset: "a1", sourceIn: 0, sourceOut: second, start: second)
        let edit = try await rig.endpoint.perform(InsertClip(track: "v1", clip: clip), actor: "user")
        #expect(edit.seq == seq + 1)
        #expect(await count.reads == 1)
        deadline.finish()
        #expect(await waiting.value?.structured == ["draft": .int(id), "status": "pending", "message": "还没定"])
        #expect(await count.reads == 2)
        let after = try await rig.endpoint.draft(id)
        #expect(after?.status == before?.status && after?.steps == before?.steps && after?.baseline == before?.baseline)
        #expect(try rig.journalCount() == seq + 1)
        await rig.endpoint.close()
    }

    @Test(arguments: ["adopted", "discarded", "cancelled", "closed"])
    func deadlineReadsTheSavedOutcomeBeforeTheEventArrives(_ expected: String) async throws {
        let rig = try await Rig(start: false)
        let id = try await pending(rig.tools)
        let watch = DraftWatch(rig.endpoint)
        let (delivered, deliver) = AsyncStream<Void>.makeStream()
        let holdEvent = watch.listen { event in
            if event.covers(id) { for await _ in delivered {} }
        }
        let (clock, deadline) = AsyncStream<Void>.makeStream()
        let (reads, reading) = AsyncStream<DraftStatus?>.makeStream()
        let (rechecked, releaseRead) = AsyncStream<Void>.makeStream()
        defer { deliver.finish(); deadline.finish(); releaseRead.finish(); holdEvent.cancel(); watch.stop() }
        let review = DraftReview(rig.endpoint, watch: watch, sleep: { _ in for await _ in clock {} }) { id in
            let view = try await rig.endpoint.draft(id)
            reading.yield(view?.status)
            if view?.status != .pending { for await _ in rechecked {} }
            return view
        }
        let waiting = Task {
            defer { reading.finish() }
            return try await review.wait(draft: id, actor: actor, timeout: .seconds(3))
        }
        var received = reads.makeAsyncIterator()
        try #require(await received.next() == .some(.pending))
        if expected == "discarded" { try await rig.endpoint.discardDraft(id, actor: "user") }
        else { _ = try await rig.endpoint.adoptDraft(id, actor: "user") }
        let saved = try #require(try await rig.endpoint.draft(id))
        try #require(saved.status == (expected == "discarded" ? .discarded : .adopted))
        deadline.finish()
        if expected == "cancelled" || expected == "closed" {
            try #require(await received.next() == .some(.adopted))
            if expected == "cancelled" { waiting.cancel() }
            else { review.stop(); await rig.endpoint.close() }
        }
        releaseRead.finish()
        let result = try await waiting.value.structured
        #expect(result?["status"] == .string(expected == "closed" ? "cancelled" : expected))
        if expected == "adopted" { #expect(result?["seq"] == .int(saved.adoptedSeq)) }
        deliver.finish()
        if expected != "closed" { await rig.endpoint.close() }
    }

    @Test(.timeLimit(.minutes(1))) func cancellingTheReviewWaitReturnsImmediately() async throws {
        let rig = try await Rig(start: false)
        let (reads, signal) = AsyncStream<Void>.makeStream()
        let review = DraftReview(rig.endpoint) { id in
            let view = try await rig.endpoint.draft(id)
            signal.yield(())
            return view
        }
        let tools = AgentTools(endpoint: rig.endpoint, draftReview: { review })
        let id = try await pending(tools)
        let waiting = Task { await tools.call("await_review", arguments: ["max_wait_seconds": 600], actor: actor) }
        var started = reads.makeAsyncIterator()
        _ = await started.next()
        waiting.cancel()
        #expect(await waiting.value?.structured == ["status": "cancelled", "message": "已取消"])
        #expect(try await rig.endpoint.draft(id)?.status == .pending)
        await rig.endpoint.close()
    }

    @Test func replayedToolUseReturnsItsOriginalReceipt() async throws {
        let rig = try await Rig(start: false)
        let call = ContentBlock.toolUse(id: "same-id", name: "insert_clip", input: .object(insertArgs("c")))
        let replies = Replies([http(200, message([call])), http(500, ["error": ["message": "断线"]]),
                               http(200, message([call])), http(200, message([ContentBlock.text("好了")], stop: "end_turn"))])
        let model = AnthropicClient(transport: ScriptedTransport(replies: replies), apiKey: { "fake-key" })
        let assistant = Assistant(model: model, tools: rig.tools, consent: Gate(allow: Set(DataScope.allCases)))
        await #expect(throws: ModelError.self) { try await assistant.send("放一段") }
        let first = try #require(await assistant.history.last?.content.first)
        _ = try await assistant.send("重试")
        let history = await assistant.history
        let second = try #require(history.dropLast().last?.content.first)
        var original = try #require(JSONValue.parse(Data(inner(first).utf8)).objectValue)
        original["duplicate"] = true
        #expect(try JSONValue.parse(Data(inner(second).utf8)) == .object(original))
        let drafts = await rig.endpoint.liveDrafts()
        #expect(drafts.count == 1 && drafts.first?.steps.count == 1)
        let id = try #require(drafts.first?.id)
        _ = try await rig.endpoint.propose(actor: actor, title: "放一段")
        _ = try await rig.endpoint.adoptDraft(id, actor: "user")
        #expect(try rig.journalCount() == 2)
        await rig.endpoint.close()
    }

    @Test func explicitRequestKeyTakesPrecedenceOverTheCallKey() async throws {
        let rig = try await Rig(start: false)
        var args = insertArgs("c")
        args["request_key"] = "explicit"
        let first = await rig.tools.call("insert_clip", arguments: args, actor: actor, requestKey: "first-id")
        let replay = await rig.tools.call("insert_clip", arguments: args, actor: actor, requestKey: "different-id")
        #expect(first?.isError == false)
        #expect(replay?.structured?["duplicate"] == true)
        #expect(replay?.structured?["steps"] == 1)
        await rig.endpoint.close()
    }
}

private actor DraftReadCount {
    private(set) var reads = 0
    func increment() { reads += 1 }
}
