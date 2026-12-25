// App 快测和 Agent 快测各自编译，沿用 AssistantTests 的脚本模型和 HTTP 回复替身。
// 外盘 SQLite 的建库和同步写入可能让本组超过 5 秒。
@testable import Agent
import Foundation
import Kernel
import Testing

@MainActor
@Suite struct AssistantServiceTests {
    @Test func switchingWorksAndGoingHomeCancelTheWaitingSend() async throws {
        let rig = try Rig()
        defer { rig.clean() }
        let (entered, onEnter) = AsyncStream<Void>.makeStream()
        let release = Latch()
        let (finished, onFinish) = AsyncStream<Bool>.makeStream()
        let model = ScriptedModel([reply("乙作品")]) { request in
            guard request.messages.last?.content == [ContentBlock.text("长任务")] else { return nil }
            onEnter.yield(())
            // 这个替身故意等明确的放行，即使任务已收到取消也不会先返回。
            await release.wait()
            onFinish.yield(Task.isCancelled)
            return reply("迟到的回复")
        }
        let service = rig.service(model: model)
        let firstWork = try rig.work("first")
        service.attach(firstWork)
        let first = try #require(service.session)
        service.attach(firstWork)
        #expect(service.session === first)
        let waiting = Task { try await first.send("长任务") }
        var starts = entered.makeAsyncIterator()
        _ = await starts.next()
        await #expect(throws: AssistantError.busy) { try await first.send("另一条") }

        service.attach(try rig.work("second"))
        let second = try #require(service.session)
        #expect(second !== first)
        do {
            _ = try await waiting.value
            Issue.record("换作品后仍收到了上一轮回复")
        } catch {
            #expect(error.localizedDescription == "已取消")
        }
        #expect(await first.history.isEmpty)
        #expect(await second.history.isEmpty)
        #expect(try await second.send("你好").text == "乙作品")
        var cancellation = finished.makeAsyncIterator()
        await release.open()
        #expect(await cancellation.next() == true)

        service.attach(nil)
        #expect(service.session == nil)
        await #expect(throws: AssistantSessionError.cancelled) { try await second.send("返回首页以后") }
        await rig.close()
    }

    @Test func returningHomeCancelsAQuestionInProgress() async throws {
        let rig = try Rig()
        defer { rig.clean() }
        let (asked, onAsk) = AsyncStream<Set<DataScope>>.makeStream()
        let (cancelled, onCancel) = AsyncStream<Void>.makeStream()
        let release = Latch()
        let model = ScriptedModel([
            ModelResponse(content: [ContentBlock.toolUse(id: "read", name: "read_project", input: [:])], stopReason: "tool_use")
        ])
        let service = rig.service(model: model, ask: { scopes in
            await withTaskCancellationHandler {
                onAsk.yield(scopes)
                await release.wait()
                return [.projectStructure: .always]
            } onCancel: {
                onCancel.yield(())
            }
        })
        service.attach(try rig.work("first"))
        let session = try #require(service.session)
        let waiting = Task { try await session.send("读工程") }
        var questions = asked.makeAsyncIterator()
        #expect(await questions.next() == [.projectStructure])
        service.attach(nil)
        #expect(service.session == nil)
        await #expect(throws: AssistantSessionError.cancelled) { try await waiting.value }
        var cancellations = cancelled.makeAsyncIterator()
        _ = await cancellations.next()
        await release.open()
        #expect(await session.history.isEmpty)
        #expect(rig.preferences.alwaysAllowed.isEmpty)
        await rig.close()
    }

    @Test func cancellingTheCallerStopsItsTurnAndKeepsTheWorkSession() async throws {
        let rig = try Rig()
        defer { rig.clean() }
        let (entered, onEnter) = AsyncStream<Void>.makeStream()
        let (cancelled, onCancel) = AsyncStream<Void>.makeStream()
        let release = Latch()
        let model = ScriptedModel([]) { _ in
            await withTaskCancellationHandler {
                onEnter.yield(())
                await release.wait()
                return reply("迟到的回复")
            } onCancel: {
                onCancel.yield(())
            }
        }
        let service = rig.service(model: model)
        service.attach(try rig.work("first"))
        let session = try #require(service.session)
        let waiting = Task { try await session.send("长任务") }
        var starts = entered.makeAsyncIterator()
        _ = await starts.next()

        waiting.cancel()
        await #expect(throws: AssistantSessionError.cancelled) { try await waiting.value }
        var cancellations = cancelled.makeAsyncIterator()
        _ = await cancellations.next()
        #expect(service.session === session)
        await #expect(throws: AssistantError.busy) { try await session.send("旧任务还没收尾") }
        await release.open()
        await rig.close()
    }

    @Test func stoppingTheSessionTurnCancelsItsReviewWait() async throws {
        try await checkReviewTurn(.cancelWhileWaiting)
    }

    @Test(arguments: [false, true])
    func reviewExpiryReportsPendingUnlessStoppedBeforeTheNextModelRequest(_ stop: Bool) async throws {
        try await checkReviewTurn(stop ? .cancelBeforeRequest : .expire)
    }

    private enum ReviewRun { case cancelWhileWaiting, expire, cancelBeforeRequest }

    private func checkReviewTurn(_ action: ReviewRun) async throws {
        let rig = try Rig()
        defer { rig.clean() }
        let work = try rig.work("review")
        let deadline = ReviewTestDeadline()
        let review = DraftReview(work.engine, sleep: deadline.sleep) { try await work.engine.draft($0) }
        let model = ScriptedModel([
            ModelResponse(content: [addText(id: "title", text: "示例标题")], stopReason: "tool_use"),
            ModelResponse(content: [ContentBlock.toolUse(id: "submit", name: "propose", input: ["title": "加标题"])],
                          stopReason: "tool_use"),
            ModelResponse(content: [ContentBlock.toolUse(id: "wait", name: "await_review", input: ["max_wait_seconds": 3])],
                          stopReason: "tool_use"),
            reply("还没定"),
        ])
        let (dispatching, signal) = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        let service = rig.service(model: model, ask: { _ in [.projectStructure: .session] }) { line in
            guard action == .cancelBeforeRequest, line.hasPrefix("第 4 次请求模型") else { return }
            signal.yield(())
            release.wait()
        }
        service.attach(work, review: review)
        let session = try #require(service.session)
        let waiting = Task {
            defer { deadline.started.continuation.finish(); signal.finish() }
            return try await session.send("加一个标题，采用后继续")
        }
        defer { release.signal(); waiting.cancel() }
        var started = deadline.started.stream.makeAsyncIterator()
        try #require(await started.next() == .seconds(3))
        if action != .cancelWhileWaiting { deadline.advance() }
        if action == .cancelBeforeRequest {
            var boundary = dispatching.makeAsyncIterator()
            _ = try #require(await boundary.next())
        }
        if action != .expire {
            waiting.cancel()
            release.signal()
            await #expect(throws: AssistantSessionError.cancelled) { try await waiting.value }
            await session.waitForTurnToFinish()
            #expect(await model.requests.count == 3)
        } else {
            #expect(try await waiting.value.text == "还没定")
            #expect(await model.requests.count == 4)
            let block = try #require(await model.requests.last?.messages.last?.content.last)
            #expect(block["tool_use_id"] == "wait" && block["is_error"] == false)
            let text = try #require(block["content"]?.arrayValue?.first?["text"]?.stringValue)
            #expect(try JSONValue.parse(Data(text.utf8))["status"] == "pending")
        }
        #expect(await work.engine.liveDrafts().map(\.status) == [.pending])
        service.attach(nil)
        await rig.close()
    }

    @Test func mcpCanReadAReviewOutcomeForTheOpenWork() async throws {
        let rig = try Rig()
        defer { rig.clean() }
        let endpoint = WorkEndpoint()
        let first = try rig.work("first")
        endpoint.attach(first)
        let mcp = MCPSession(tools: AgentTools(endpoint: endpoint, draftReview: endpoint.draftReview))
        func call(_ name: String, _ arguments: JSONValue = [:]) async throws -> JSONValue {
            let request: JSONValue = ["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                      "params": ["name": .string(name), "arguments": arguments]]
            return try JSONValue.parse(#require(await mcp.handle(request.bytes).bytes))["result"] ?? .null
        }
        let step = try #require(addText(id: "title", text: "示例标题")["input"])
        #expect(try await call("add_text", step)["isError"] == false)
        let proposal = try await call("propose", ["title": "加标题"])
        let id = try #require(proposal["structuredContent"]?["draft"]?.intValue)
        try await first.engine.discardDraft(id, actor: "user")
        #expect(try await call("await_review")["structuredContent"]?["status"] == "discarded")
        endpoint.attach(try rig.work("second"))
        #expect(try await call("await_review")["isError"] == true)
        endpoint.attach(nil)
        await rig.close()
    }

    @Test func alwaysConsentPersistsByScopeAndClearingAsksAgain() async throws {
        let rig = try Rig()
        defer { rig.clean() }
        let model = ScriptedModel(Array(repeating: [
            ModelResponse(content: [ContentBlock.toolUse(id: "read", name: "read_project", input: [:])], stopReason: "tool_use"),
            reply("看到了")
        ], count: 4).flatMap { $0 })
        let questions = Questions()
        let service = rig.service(model: model, ask: { await questions.ask($0) })
        service.attach(try rig.work("first"))
        let first = try #require(service.session)
        #expect(try await first.send("读").toolCalls.first?.withheld.isEmpty == true)
        #expect(try await first.send("再读").toolCalls.first?.withheld.isEmpty == true)
        #expect(await questions.scopes == [[.projectStructure]])

        let reopened = AssistantPreferences(try #require(UserDefaults(suiteName: rig.suite)))
        #expect(reopened.alwaysAllowed == [.projectStructure])
        let frameConsent = PreferenceConsent(preferences: reopened, ask: { _ in [.frames: .always] })
        #expect(await frameConsent.request([.frames]) == [.frames])
        service.attach(try rig.work("second"))
        let second = try #require(service.session)
        #expect(try await second.send("换作品后读").toolCalls.first?.withheld.isEmpty == true)
        #expect(await questions.scopes == [[.projectStructure]])

        service.clearAlways(.projectStructure)
        #expect(reopened.alwaysAllowed == [.frames])
        #expect(service.session === second)
        #expect(await second.history.isEmpty)
        #expect(try await second.send("清掉后读").toolCalls.first?.withheld.isEmpty == true)
        #expect(await model.requests.dropLast().last?.messages == [
            ModelMessage(role: .user, content: [ContentBlock.text("清掉后读")])
        ])
        #expect(await questions.scopes == [[.projectStructure], [.projectStructure]])
        await rig.close()
    }

    @Test func consentReusesSessionOnlyAndIgnoresUnrequestedGrants() async throws {
        let rig = try Rig()
        defer { rig.clean() }
        let questions = Questions()
        let ask: PreferenceConsent.Ask = { scopes in
            _ = await questions.ask(scopes)
            return [.frames: .session, .mediaPaths: .always]
        }
        let first = PreferenceConsent(preferences: rig.preferences, ask: ask)
        #expect(await first.request([.frames]) == [.frames])
        #expect(await first.request([.frames, .transcripts]) == [.frames])
        #expect(rig.preferences.alwaysAllowed.isEmpty)
        let second = PreferenceConsent(preferences: rig.preferences, ask: ask)
        #expect(await second.request([.frames]) == [.frames])
        #expect(await questions.scopes == [[.frames], [.transcripts], [.frames]])
    }

    @Test func modelSettingsAndKeyStayInTheirOwnStores() async throws {
        let rig = try Rig()
        defer { rig.clean() }
        let secret = "sk-test-" + UUID().uuidString
        let log = LogSink()
        let replies = Replies([
            (["content": [addText(id: "title", text: "示例标题")], "stop_reason": "tool_use"], 200),
            (["content": [ContentBlock.text("好了")], "stop_reason": "end_turn"], 200),
            (["error": ["message": .string(secret)], "request_id": .string(secret)], 401),
            (["content": [addText(id: "echo", text: secret)], "stop_reason": "tool_use"], 200)
        ])
        let service = rig.service(transport: replies, ask: { _ in [.projectStructure: .session] }, log: log.add)
        #expect(rig.preferences.modelName == AnthropicConfig().model)
        #expect(rig.preferences.fallbacks)
        #expect(try await !service.hasKey())
        rig.preferences.modelName = "local-test-model"
        rig.preferences.fallbacks = false
        try await service.setKey(secret)
        #expect(try await service.hasKey())
        let reopened = AssistantPreferences(try #require(UserDefaults(suiteName: rig.suite)))
        #expect(reopened.modelName == "local-test-model")
        #expect(!reopened.fallbacks)

        let work = try rig.work("first")
        service.attach(work)
        let session = try #require(service.session)
        let reply = try await session.send("加一段文字")
        #expect(reply.text == "好了")
        #expect(reply.toolCalls.map(\.isError) == [false])
        #expect(await work.engine.liveDrafts().map(\.actor) == [Assistant.actorName])
        #expect(await work.engine.lastSeq == 0)
        let first = try #require(await replies.requests.first)
        #expect(first.value(forHTTPHeaderField: "x-api-key") == secret)
        #expect(first.value(forHTTPHeaderField: "anthropic-beta") == nil)
        let body = try JSONValue.parse(try #require(first.httpBody))
        #expect(body["model"] == "local-test-model" && body["fallbacks"] == nil)
        #expect(!body.text.contains(secret))

        for prompt in ["返回错误", "回显密钥"] {
            do {
                _ = try await session.send(prompt)
                Issue.record("包含密钥的回复应该报错")
            } catch {
                let errorIncludesKey = error.localizedDescription.contains(secret)
                #expect(!errorIncludesKey)
            }
        }
        #expect(log.text.contains("第 1 次请求模型"))
        let logIncludesKey = log.text.contains(secret)
        #expect(!logIncludesKey)
        let historyIncludesKey = await session.history.flatMap(\.content).contains { $0.text.contains(secret) }
        #expect(!historyIncludesKey)
        try await service.setKey(nil)
        #expect(try await !service.hasKey())
        await #expect(throws: ModelError.missingKey) { try await session.send("密钥已清除") }
        let domain = try #require(rig.defaults.persistentDomain(forName: rig.suite))
        #expect(!String(describing: domain).contains(secret))

        let files = try rig.projectFiles()
        #expect(files.contains { $0.path == work.engine.path })
        for file in files {
            let fileIncludesKey = try Data(contentsOf: file).range(of: Data(secret.utf8)) != nil
            #expect(!fileIncludesKey, "\(file.lastPathComponent)")
        }
        await rig.close()
    }
}

struct ReviewTestDeadline {
    let started = AsyncStream<Duration>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let clock = AsyncStream<Void>.makeStream()

    func sleep(_ duration: Duration) async {
        started.continuation.yield(duration)
        for await _ in clock.stream {}
    }

    func advance() { clock.continuation.finish() }
}

@MainActor
final class Rig {
    let dir: URL
    let suite = "AssistantServiceTests." + UUID().uuidString
    let defaults: UserDefaults
    let preferences: AssistantPreferences
    private var engines: [Engine] = []

    init() throws {
        let env = ProcessInfo.processInfo.environment
        let temp = URL(fileURLWithPath: try #require(env["TMPDIR"]), isDirectory: true).standardizedFileURL
        let library = URL(fileURLWithPath: try #require(env["EDITING_AGENT_LIBRARY_DIR"]), isDirectory: true).standardizedFileURL
        try #require(library.deletingLastPathComponent().path == temp.path)
        dir = library.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defaults = try #require(UserDefaults(suiteName: suite))
        preferences = AssistantPreferences(defaults)
    }

    func work(_ id: String, options: StoreOptions = .init()) throws -> WorkEndpoint.Target {
        let engine = try Engine.open(dir.appendingPathComponent(id + ".sqlite").path, options: options)
        engines.append(engine)
        return .init(id: id, name: id, engine: engine)
    }

    func service(model: (any ModelClient)? = nil, transport: any HTTPTransport = Replies([]),
                 ask: @escaping PreferenceConsent.Ask = { _ in [:] },
                 log: @escaping @Sendable (String) -> Void = { _ in }) -> AssistantService {
        AssistantService(preferences: preferences, keys: MemoryKeyStore(), ask: ask, model: model, transport: transport, log: log)
    }

    func close() async {
        for engine in engines { await engine.close() }
    }

    func projectFiles() throws -> [URL] {
        let entries = try #require(FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey]))
        return try entries.compactMap { entry in
            guard let url = entry as? URL, try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { return nil }
            return url
        }
    }

    func clean() {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: dir)
    }
}

actor ScriptedModel: ModelClient {
    private var script: [ModelResponse]
    private(set) var requests: [ModelRequest] = []
    private let before: @Sendable (ModelRequest) async -> ModelResponse?

    init(_ script: [ModelResponse], before: @escaping @Sendable (ModelRequest) async -> ModelResponse? = { _ in nil }) {
        self.script = script
        self.before = before
    }

    func send(_ request: ModelRequest) async throws -> ModelResponse {
        requests.append(request)
        if let response = await before(request) { return response }
        guard !script.isEmpty else { throw ModelError.badResponse("脚本用完了") }
        return script.removeFirst()
    }
}

actor Replies: HTTPTransport {
    private var script: [(JSONValue, Int)]
    private(set) var requests: [URLRequest] = []

    init(_ script: [(JSONValue, Int)]) { self.script = script }

    func send(_ request: URLRequest) throws -> (Data, Int) {
        requests.append(request)
        guard !script.isEmpty else { throw ModelError.badResponse("脚本用完了") }
        let (response, status) = script.removeFirst()
        return (response.data, status)
    }
}

private actor Questions {
    private(set) var scopes: [Set<DataScope>] = []

    func ask(_ scopes: Set<DataScope>) -> [DataScope: ConsentChoice] {
        self.scopes.append(scopes)
        return Dictionary(uniqueKeysWithValues: scopes.map { ($0, self.scopes.count == 1 ? .always : .session) })
    }
}

actor Latch {
    private var opened = false
    private var waiter: CheckedContinuation<Void, Never>?

    func wait() async {
        guard !opened else { return }
        await withCheckedContinuation { waiter = $0 }
    }

    func open() {
        opened = true
        waiter?.resume()
        waiter = nil
    }
}

private final class LogSink: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func add(_ line: String) { lock.withLock { lines.append(line) } }
    var text: String { lock.withLock { lines.joined(separator: "\n") } }
}

func reply(_ text: String) -> ModelResponse {
    ModelResponse(content: [ContentBlock.text(text)], stopReason: "end_turn")
}

func addText(id: String, text: String) -> JSONValue {
    ContentBlock.toolUse(id: id, name: "add_text", input: [
        "track": .string("titles-" + id), "id": .string(id), "start": 0, "end": .int(TimeBase.perSecond),
        "title": ["text": .string(text), "size": 40]
    ])
}
