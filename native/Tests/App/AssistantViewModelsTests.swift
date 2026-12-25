// 用临时库、独立偏好和假模型测试界面动作，不起窗口。
@testable import Agent
import Foundation
import Kernel
import Testing

@MainActor
@Suite struct AssistantViewModelsTests {
    @Test func stopCancelsTheTurn() async throws {
        let rig = try Rig()
        defer { rig.clean() }
        let (entered, signal) = AsyncStream<Void>.makeStream()
        let (finished, completion) = AsyncStream<Bool>.makeStream()
        let release = Latch()
        let service = rig.service(model: ScriptedModel([]) { _ in
            signal.yield(())
            await release.wait()
            completion.yield(Task.isCancelled)
            return reply("迟到的回复")
        })
        let pane = AssistantPaneModel(service)
        service.attach(try rig.work("first"))
        pane.prompt = "长任务"
        let turn = try #require(pane.send())
        var starts = entered.makeAsyncIterator()
        _ = await starts.next()
        #expect(pane.busy)
        pane.stop()
        #expect(turn.isCancelled)
        // 等取消传到模型才放行；变异失去取消时先放行，仍能跑到断言。
        if turn.isCancelled { await turn.value }
        await release.open()
        await turn.value
        var outcomes = finished.makeAsyncIterator()
        #expect(await outcomes.next() == true)
        #expect(pane.rows.map(\.text) == ["你：长任务", "已停止这一轮"])
        #expect(!pane.busy)
        await rig.close()
    }

    @Test func deniedScopeIsShownBeforeTheNextReplyAndHistoryResetsWithWork() async throws {
        let rig = try Rig()
        defer { rig.clean() }
        let (nextRequest, signal) = AsyncStream<ModelRequest>.makeStream()
        let release = Latch()
        let model = ScriptedModel([
            ModelResponse(content: [ContentBlock.toolUse(id: "read", name: "read_project", input: [:])],
                          stopReason: "tool_use"),
        ]) { request in
            guard request.messages.count > 1 else { return nil }
            signal.yield(request)
            await release.wait()
            return reply("继续")
        }
        let service = rig.service(model: model, ask: { _ in [.projectStructure: .deny] })
        let pane = AssistantPaneModel(service)
        service.attach(try rig.work("first"))
        pane.prompt = "读作品"
        let turn = try #require(pane.send())
        var requests = nextRequest.makeAsyncIterator()
        let outbound = try #require(await requests.next())
        #expect(outbound.messages.last?.content.first?.text.contains("用户没同意") == true)
        #expect(pane.rows.map(\.text).contains("read_project · 成功\n未发送：工程结构"))
        await release.open()
        await turn.value
        #expect(pane.rows.last?.text == "助手：继续")

        pane.prompt = "留在旧作品里的草稿"
        service.attach(try rig.work("second"))
        #expect(pane.rows.isEmpty && pane.prompt.isEmpty)
        pane.prompt = "回首页后清掉"
        service.attach(nil)
        #expect(pane.rows.isEmpty && pane.prompt.isEmpty)
        await rig.close()
    }

    @Test func showsTheToolWaitingForReviewWhileTheTurnIsStillBusy() async throws {
        let rig = try Rig()
        defer { rig.clean() }
        let work = try rig.work("review")
        let (reads, signal) = AsyncStream<Void>.makeStream()
        let review = DraftReview(work.engine) { id in
            let view = try await work.engine.draft(id)
            signal.yield(())
            return view
        }
        let model = ScriptedModel([
            ModelResponse(content: [addText(id: "title", text: "示例标题")], stopReason: "tool_use"),
            ModelResponse(content: [ContentBlock.toolUse(id: "submit", name: "propose", input: ["title": "加标题"])],
                          stopReason: "tool_use"),
            ModelResponse(content: [ContentBlock.toolUse(id: "wait", name: "await_review", input: ["max_wait_seconds": 60])],
                          stopReason: "tool_use"),
        ])
        let service = rig.service(model: model, ask: { _ in [.projectStructure: .session] })
        let pane = AssistantPaneModel(service)
        service.attach(work, review: review)
        pane.prompt = "加标题，等我采用"
        let turn = try #require(pane.send())
        var started = reads.makeAsyncIterator()
        _ = await started.next()
        #expect(pane.busy && pane.runningTool == "await_review")
        #expect(pane.rows.contains { $0.text == "propose · 成功" })
        pane.stop()
        await turn.value
        #expect(await work.engine.liveDrafts().map(\.status) == [.pending])
        service.attach(nil)
        await rig.close()
    }

    /// 执行 transcribe 时那一行说到了哪个阶段；没有阶段时照旧。
    @Test func transcriptionStageIsShownWhileTheToolRuns() async throws {
        let rig = try Rig()
        defer { rig.clean() }
        let (calls, called) = AsyncStream<Void>.makeStream()
        let transcripts = HeldTranscripts(called: called, release: Latch())
        let stages = TranscriptionService.Stages(nil)
        let service = rig.service(model: ScriptedModel([
            ModelResponse(content: [ContentBlock.toolUse(id: "t", name: "transcribe", input: [:])], stopReason: "tool_use"),
            reply("好")]), ask: { _ in [.projectStructure: .session, .transcripts: .session] })
        let pane = AssistantPaneModel(service, stages: stages)
        service.attach(try rig.work("first"), media: MediaHooks(transcripts: transcripts))
        pane.prompt = "转写"
        let turn = try #require(pane.send())
        var started = calls.makeAsyncIterator()
        _ = await started.next()
        #expect(pane.activity == "正在执行 transcribe")
        stages.send(.checking)
        let give = ContinuousClock.now + .seconds(10)
        while pane.activity == "正在执行 transcribe", ContinuousClock.now < give { await Task.yield() }
        #expect(pane.activity == "正在转写：校验模型")
        await transcripts.release.open()
        await turn.value
        #expect(pane.activity == "助手正在处理…")
        await rig.close()
    }

    @Test func keyInputClearsAfterSavingAndStatusSurvivesReopening() async throws {
        let rig = try Rig()
        defer { rig.clean() }
        let service = rig.service()
        let settings = AssistantSettingsModel(service)
        await settings.refreshKey()
        #expect(settings.keyStatus == "未设置")
        settings.keyInput = "test-" + UUID().uuidString
        await settings.saveKey()
        #expect(settings.keyInput.isEmpty && settings.keyStatus == "已设置")
        let reopened = AssistantSettingsModel(service)
        await reopened.refreshKey()
        #expect(reopened.keyInput.isEmpty && reopened.keyStatus == "已设置")
        await reopened.deleteKey()
        #expect(reopened.keyInput.isEmpty && reopened.keyStatus == "未设置")
        #expect(try await !service.hasKey())
    }

    @Test func fallbackAndConnectionErrorsAreReadable() async throws {
        let rig = try Rig()
        defer { rig.clean() }
        let transport = Replies([
            (["content": [ContentBlock.text("接着剪")], "model": "backup-model", "stop_reason": "end_turn",
              "usage": ["iterations": [["type": "fallback_message"]]]], 200),
            (["error": ["message": "internal details"]], 401)
        ])
        let service = rig.service(transport: transport)
        try await service.setKey("offline-test")
        service.attach(try rig.work("first"))
        let pane = AssistantPaneModel(service)
        pane.prompt = "第一轮"
        try await #require(pane.send()).value
        #expect(pane.rows.contains { $0.text == "原模型拒绝了请求，已换用 backup-model 继续。" })
        pane.prompt = "第二轮"
        try await #require(pane.send()).value
        #expect(pane.rows.last?.text == "模型服务未接受密钥，请到设置检查密钥。")
        await rig.close()
    }

    @Test func writesFourPathsOnlyAfterValidatingTheFolder() async throws {
        let rig = try Rig()
        defer { rig.clean() }
        let settings = AssistantSettingsModel(rig.service())
        let gate = FileGate(label: "assistant-tests")
        let fm = FileManager.default
        let root = rig.dir.appendingPathComponent("转写 环境")
        for path in ["venv/bin", "worker"] {
            try fm.createDirectory(at: root.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        for path in ["venv/bin/python", "ffmpeg", "worker/run.py", "worker/worker.py", "worker/offline.py"] {
            let file = root.appendingPathComponent(path)
            try Data().write(to: file)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        }
        let config = rig.dir.appendingPathComponent(TranscriptionSetup.fileName)
        await settings.configureTranscription(root, library: rig.dir.path, gate: gate)
        #expect(settings.transcriptionStatus.contains("models"))
        #expect(!fm.fileExists(atPath: config.path))
        try fm.createDirectory(at: root.appendingPathComponent("models"), withIntermediateDirectories: false)
        await settings.configureTranscription(root, library: rig.dir.path, gate: gate)
        #expect(settings.transcriptionStatus == "已保存转写环境。")
        let decoded = try TranscriptionSetup.configuration(library: rig.dir.path)
        #expect(decoded.python.path == root.appendingPathComponent("venv/bin/python").path)
        #expect(decoded.models.path == root.appendingPathComponent("models").path)
        #expect(decoded.ffmpeg.path == root.appendingPathComponent("ffmpeg").path)
        #expect(decoded.workerDirectory.path == root.appendingPathComponent("worker").path)
        let saved = try Data(contentsOf: config)
        try fm.removeItem(at: root.appendingPathComponent("models"))
        await settings.configureTranscription(root, library: rig.dir.path, gate: gate)
        #expect(settings.transcriptionStatus.contains("models"))
        #expect(try Data(contentsOf: config) == saved)
    }
}

/// transcribe 停在这里等放行。
private struct HeldTranscripts: TranscriptProvider {
    let called: AsyncStream<Void>.Continuation
    let release: Latch

    func state(of asset: Asset) async -> TranscriptState { .none }
    func transcription() -> @Sendable ([Asset], Duration) async -> [TranscriptState] {
        { assets, _ in
            called.yield(())
            await release.wait()
            return assets.map { _ in .none }
        }
    }
}
