import Agent
import Foundation
import Kernel
import Testing

@Suite struct TeamComparisonTests {
    let editor = BuiltinAssistants.all[0]
    let intents = ["保留叙事", "精简节奏", "强化开头"]
    let selection = TeamSelection.clips(["a", "b", "c"])
    let sentinel = "/private/C121153-path-sentinel.mov"

    private func seeded() async throws -> Rig {
        let rig = try await Rig(start: false)
        let media = try #require(await rig.endpoint.document().assets["a1"]?.media)
        _ = try await rig.endpoint.perform(ImportAsset(asset: Asset(id: sentinel, path: sentinel, bookmark: Data([1, 2]),
            size: 1, modified: 0, fingerprint: "0000000000000001", media: media)), actor: "user")
        for (id, start, length) in [("a", 0, 2), ("b", 3, 1), ("c", 5, 1)] {
            _ = try await rig.endpoint.perform(InsertClip(track: sentinel, clip: Clip(id: id, asset: sentinel, sourceIn: 0,
                sourceOut: Ticks(length) * second, start: Ticks(start) * second)), actor: "user")
        }
        return rig
    }

    private func call(_ name: String, _ args: JSONValue = [:], id: String = "same-id") -> JSONValue {
        ContentBlock.toolUse(id: id, name: name, input: args)
    }

    private func uses(_ blocks: JSONValue...) -> ModelResponse { ModelResponse(content: blocks, stopReason: "tool_use") }

    private var done: ModelResponse { ModelResponse(content: [ContentBlock.text("完成")], stopReason: "end_turn") }

    private var scripts: [Int: [ModelResponse]] {
        [
            1: [uses(call("split_clip", ["clip": "c1", "at": .int(second), "newID": "c4"])), done],
            2: [uses(call("delete_clip", ["clip": "c3", "ripple": false])),
                uses(call("delete_clip", ["clip": "c3", "ripple": false])), done],
            3: [uses(call("move_clip", ["clip": "c3", "start": .int(7 * second)]),
                     call("set_canvas", ["width": 1080, "height": 1920], id: "canvas")), done],
        ]
    }

    private func run(_ rig: Rig, _ model: VersionModel, _ consent: Gate = Gate(allow: [.projectStructure]),
                     selection: TeamSelection? = nil, tools: AgentTools? = nil) async throws -> TeamResult {
        try await Team.runThree("调整这几个片段", assistant: editor, selection: selection ?? self.selection,
                                model: model, tools: tools ?? rig.tools, consent: consent)
    }

    @Test func threeIntentsShareOneConsentAndComparisonRound() async throws {
        let rig = try await seeded()
        _ = try await rig.endpoint.setAutoAdopt(true, actor: "user")
        let basis = await rig.endpoint.currentState()
        let active = Calls()
        let tools = rig.tools
        let model = VersionModel(scripts, hooks: [1: {
            // 模型开始时这一版的租约已经持有，取消或结束后应释放。
            active.add(tools.leases.isHeld("agent:team-comparison") ? "held" : "missing")
        }], intents: intents)
        let gate = Gate(allow: Set(DataScope.allCases))
        let result = try #require(try? await run(rig, model, gate), "三个执行者必须能各自拿到租约")
        let versions = result.versions
        #expect(Set(versions.map(\.actor)).count == 3)
        #expect(await gate.asked == [[.projectStructure]])
        #expect(active.list == ["held"])
        #expect(versions.map(\.intent) == intents.map(Optional.some))
        #expect(versions.map(\.state) == [.proposed, .proposed, .proposed])
        #expect(versions.map(\.usage.modelRequests) == [2, 3, 2] && versions.map(\.usage.toolCalls) == [1, 2, 2])
        #expect(versions.allSatisfy { $0.usage.stop == .completed && !rig.tools.leases.isHeld($0.actor) })
        let drafts = versions.compactMap(\.draft)
        let round = try #require(result.reviewRound)
        #expect(round.roundID == result.round && round.draftIDs == drafts && round.baselineSeq == basis.seq)
        #expect(try await rig.endpoint.reviewRound(result.round) == round)
        #expect(await rig.endpoint.lastSeq == basis.seq)
        for (i, draft) in drafts.enumerated() {
            let view = try #require(try await rig.endpoint.draft(draft))
            let actor = versions[i].actor
            #expect(view.baseline == basis.seq && view.actor == actor)
            let key = actor + "/same-id"
            #expect(try rawInt(rig.dbPath, "SELECT count(*) FROM request WHERE key = '\(key)'") == 1)
        }
        let compared = try await Compare.summarize(drafts, endpoint: rig.endpoint)
        #expect(compared.map(\.steps) == [1, 1, 2])  // 删除重发没有多落一步
        #expect(compared.map(\.duration) == [6 * second, 4 * second, 8 * second])
        #expect(compared.map(\.removed) == [[], ["c"], []])
        #expect(compared.map(\.added) == [[versions[0].actor + "/c4"], [], []])
        #expect(compared.map(\.moved) == [[], [], ["c"]])
        #expect(compared[2].canvas?.new?.height == 1920)
        let chosen = try #require(try await rig.endpoint.draft(drafts[1]))
        _ = try await rig.endpoint.chooseReviewDraft(roundID: round.roundID, draft: chosen.reviewReference, actor: "user")
        #expect(await rig.endpoint.lastSeq == basis.seq + 1)
        let now = try await Compare.refresh(compared, DraftReread(drafts: Set(drafts)), endpoint: rig.endpoint)
        #expect(now.map(\.status) == [.discarded, .adopted, .discarded])
    }

    @Test func aFailedVersionLeavesTheOthersReadyToPreview() async throws {
        let rig = try await seeded()
        var script = scripts
        script[2]?.removeLast()
        let model = VersionModel(script, intents: intents)
        let result = try await run(rig, model)
        let v = result.versions
        #expect(v[0].state == .previewOnly && v[2].state == .previewOnly)
        #expect(v[1].state == .failed("第 2 版没有脚本") && v[1].usage.stop == .failed)
        #expect(result.reviewRound == nil)
        for i in [0, 1, 2] {
            let id = try #require(v[i].draft)
            let view = try #require(try await rig.endpoint.draft(id))
            #expect(view.status == (i == 1 ? .discarded : .open))
        }
        let visible = try await Compare.summarize([try #require(v[0].draft), try #require(v[2].draft)], endpoint: rig.endpoint)
        #expect(visible.map(\.duration) == [6 * second, 8 * second])
    }

    @Test func overBudgetStopsBeforeRunningAnyOfTheBatch() async throws {
        let rig = try await seeded()
        let read = call("read_project")
        let edit = scripts[2]![0]
        let model = VersionModel([1: [uses(edit.content[0], read, read, read, read), done],
                                  2: Array(repeating: uses(read, read, read, read), count: 9),
                                  3: [done]], intents: intents)
        let result = try await run(rig, model)
        #expect(result.versions.map(\.usage.stop) == [.budget, .budget, .completed])
        #expect(result.versions.map(\.usage.modelRequests) == [1, 8, 1])
        #expect(result.versions.map(\.usage.toolCalls) == [0, 32, 0])
        #expect(result.versions.map(\.draft) == [nil, nil, nil])
        #expect(result.versions[0].state == .failed("单轮工具调用超过上限"))
    }

    @Test func cancelledRunNeverSendsAnotherModelRequest() async throws {
        let rig = try await seeded()
        let barrier = ModelBarrier()
        let (entered, signal) = AsyncStream<Void>.makeStream()
        let hook: @Sendable () async throws -> Void = { await barrier.enter(signal) }
        let model = VersionModel(scripts, hooks: [1: hook, 2: hook, 3: hook], intents: intents)
        let task = Task { try await run(rig, model) }
        for await _ in entered { break }
        task.cancel()
        await barrier.release()
        let result = try await task.value
        #expect(await model.requests.values.map(\.count).sorted() == [1, 1, 1])
        #expect(result.versions.map(\.usage.stop) == [.cancelled, .cancelled, .cancelled])
        #expect(result.versions.map(\.usage.toolCalls) == [0, 0, 0])
        #expect(await rig.endpoint.liveDrafts().isEmpty)
    }

    @Test func cancellingWhileConsentIsOpenStopsTheSharedPrompt() async throws {
        let rig = try await seeded()
        let (entered, signal) = AsyncStream<Void>.makeStream()
        let gate = WaitingConsent(entered: signal)
        let model = VersionModel(scripts, intents: intents)
        let task = Task {
            try await Team.runThree("调整片段", assistant: editor, selection: selection, model: model,
                                    tools: rig.tools, consent: gate)
        }
        for await _ in entered { break }
        task.cancel()
        let result = try await task.value
        #expect(await gate.cancelled)
        #expect(await model.requests.values.allSatisfy { $0.count == 1 })
        #expect(result.versions.map(\.usage.stop) == [.cancelled, .cancelled, .cancelled])
        #expect(await rig.endpoint.liveDrafts().isEmpty)
    }

    @Test func currentProjectEditCannotOpenDraftAtNewBaseline() async throws {
        let rig = try await seeded()
        let baseline = await rig.endpoint.lastSeq
        let model = VersionModel(scripts, hooks: [2: {
            _ = try await rig.endpoint.perform(SetCanvas(width: 1280, height: 720), actor: "user")
            _ = try await rig.endpoint.undo(actor: "user")
        }], intents: intents)
        let result = try await run(rig, model)
        #expect(result.baselineSeq == baseline && result.reviewRound == nil)
        #expect(result.versions.map(\.state) == [.stale, .stale, .stale])
        #expect(await rig.endpoint.liveDrafts().allSatisfy { $0.baseline == baseline && $0.status == .open })
    }

    @Test func completedRoundBecomesStaleAfterAnEdit() async throws {
        let rig = try await seeded()
        let result = try await run(rig, VersionModel(scripts, intents: intents))
        let round = try #require(result.reviewRound)
        _ = try await rig.endpoint.perform(SetCanvas(width: 1280, height: 720), actor: "user")
        #expect(try await rig.endpoint.reviewRound(round.roundID)?.state == .stale)
        #expect(try await Compare.summarize(round.draftIDs, endpoint: rig.endpoint).map(\.stale) == [true, true, true])
    }

    @Test func equivalentSplitsCannotEnableSelection() async throws {
        let rig = try await seeded()
        let same = (4...6).map { n in
            uses(call("split_clip", ["clip": "c1", "at": .int(second), "newID": .string("c\(n)")]))
        }
        let model = VersionModel([1: [same[0], done], 2: [same[1], done], 3: [same[2], done]], intents: intents)
        let result = try await run(rig, model)
        #expect(result.versions.map(\.state) == [.previewOnly, .previewOnly, .previewOnly])
        let pending = try await rig.endpoint.pendingReviewRounds()
        #expect(result.reviewRound == nil && pending.isEmpty)
    }

    // Simulate 1,000 imports, including their effect on the baseline, without writing 1,000 journal entries.
    @Test func outboundProjectionUsesOnlyBoundedSelectionWithoutPaths() async throws {
        let rig = try await seeded()
        let read = uses(call("read_project"), call("read_project", ["clip": "c1"], id: "by-id"),
                        call("read_assets", id: "denied"), call("read_project", ["clip": "c2"], id: "out-of-window"))
        let scripts = [1: [read, done], 2: [read, done], 3: [read, done]]
        let selection = TeamSelection.window(0..<(3 * second))
        let probe = ProbeEndpoint(engine: rig.endpoint)
        let reads = Calls()
        probe.watch { reads.add($0) }
        let tools = AgentTools(endpoint: probe)
        let small = VersionModel(scripts, intents: intents)
        _ = try await run(rig, small, selection: selection, tools: tools)
        var doc = await rig.endpoint.document()
        let media = try #require(doc.assets["a1"]?.media)
        for i in 1...1000 {
            let asset = Asset(id: "unused\(i)", path: sentinel + "\(i)", bookmark: Data(), size: 1, modified: 0,
                              fingerprint: String(format: "%016x", i + 100), media: media)
            _ = try ImportAsset(asset: asset).apply(to: &doc)
        }
        probe.show(doc, commits: 1000)
        let large = VersionModel(scripts, intents: intents)
        _ = try await run(rig, large, selection: selection, tools: tools)
        #expect(reads.list == ["currentState", "currentState"])
        #expect(await small.requests == large.requests)
        for row in await large.requests.values {
            #expect(row[0].system.contains(sentinel) == false)
            #expect(Set(row[0].tools.map(\.name)) == ["read_project", "move_clip", "trim_clip", "delete_clip", "split_clip", "set_canvas"])
            let results = try #require(row.last?.messages.last?.content)
            #expect(results.count == 4)
            for item in results {
                let content = try #require(item["content"]?.arrayValue?.first?["text"]?.stringValue)
                #expect(!content.contains(sentinel) && content.utf8.count <= Team.maxToolResultBytes)
            }
            #expect(results[0]["is_error"] != true && results[1]["is_error"] != true)
            let first = try #require(results[0]["content"]?.arrayValue?.first?["text"]?.stringValue)
            #expect(try JSONValue.parse(first)["clips"]?.arrayValue?.count == 1)
            #expect(results[2]["is_error"] == true && results[3]["is_error"] == true)
        }
    }
}

private actor WaitingConsent: ConsentGate {
    let entered: AsyncStream<Void>.Continuation
    private(set) var cancelled = false

    init(entered: AsyncStream<Void>.Continuation) { self.entered = entered }

    func request(_ scopes: Set<DataScope>) async -> Set<DataScope> {
        let (blocked, hold) = AsyncStream<Void>.makeStream()
        defer { hold.finish() }
        entered.yield(())
        for await _ in blocked {}
        cancelled = Task.isCancelled
        return []
    }
}

private actor ModelBarrier {
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func enter(_ signal: AsyncStream<Void>.Continuation) async {
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
            if waiters.count == 3 { signal.yield(()) }
        }
    }

    func release() {
        for waiter in waiters { waiter.resume() }
        waiters = []
    }
}
