import Agent
import Foundation
import Kernel

enum AssistantSessionError: LocalizedError {
    case cancelled

    var errorDescription: String? { "已取消" }
}

/// 一次打开作品只建一个会话。切换作品时，先取消旧轮次并唤醒发送方，再接上新作品。
@MainActor
final class AssistantService {
    let preferences: AssistantPreferences
    private let keys: any KeyStore
    private let ask: PreferenceConsent.Ask
    var model: any ModelClient // 接上作品以前，冒烟钩子会包一层（TestHooks+Unattended）
    private let log: @Sendable (String) -> Void
    private let config: AssistantConfig
    private var comparisons: Set<String> = []
    private var teamTools: AgentTools?
    private(set) var session: AssistantSession?
    var onConversationReset: ((_ keepMethod: Bool) -> Void)?

    init(preferences: AssistantPreferences, keys: any KeyStore, ask: @escaping PreferenceConsent.Ask,
         model: (any ModelClient)? = nil, transport: any HTTPTransport = URLSessionTransport(),
         log: @escaping @Sendable (String) -> Void = { _ in }, config: AssistantConfig = AssistantConfig()) {
        self.preferences = preferences
        self.keys = keys
        self.ask = ask
        self.model = model ?? ConfiguredModel(preferences: preferences, keys: keys, transport: transport)
        self.log = log
        self.config = config
    }

    func hasKey() async throws -> Bool { try await keys.hasKey() }
    func setKey(_ key: String?) async throws { try await keys.setKey(key) }

    /// 旧对话可能含现在已撤销的数据。清空对话，防止下一次请求把旧内容一起发出去。
    func clearAlways(_ scope: DataScope) {
        guard preferences.removeAlways(scope) else { return }
        session?.resetHistory()
        onConversationReset?(true)
    }

    func attach(_ target: WorkEndpoint.Target?, media: MediaHooks = MediaHooks(), review: DraftReview? = nil) {
        if let target, session?.engine === target.engine { return }
        session?.end()
        teamTools = nil
        session = target.map { target in
            let review = review ?? DraftReview(target.engine)
            let tools = AgentTools(endpoint: target.engine, media: media, draftReview: { review })
            teamTools = tools
            return AssistantSession(engine: target.engine, review: review, baseConfig: config) { [model, log, preferences, ask] config in
                let consent = PreferenceConsent(preferences: preferences, ask: ask)
                return Assistant(model: model, tools: tools, consent: consent, config: config, log: log)
            }
        }
        onConversationReset?(false)
    }

    func runThree(_ text: String, selection: TeamSelection, engine: Engine) async throws -> TeamResult {
        guard session?.engine === engine, let tools = teamTools, !Task.isCancelled else {
            throw AssistantSessionError.cancelled
        }
        let work = engine.path
        guard comparisons.insert(work).inserted else { throw AssistantError.busy }
        defer { comparisons.remove(work) }
        return try await Team.runThree(text, assistant: BuiltinAssistants.all[0], selection: selection,
                                       model: model, tools: tools,
                                       consent: PreferenceConsent(preferences: preferences, ask: ask), log: log)
    }
}

@MainActor
final class AssistantSession {
    private typealias TurnResult = Result<AssistantReply, any Error>

    private struct Turn {
        let id: UUID
        let task: Task<Void, Never>
        let response: AsyncStream<TurnResult>.Continuation
    }

    fileprivate let engine: Engine
    private let review: DraftReview
    private let makeAssistant: (AssistantConfig) -> Assistant
    private let baseConfig: AssistantConfig
    private var config: AssistantConfig
    private let methodGate = FileGate(label: "assistant-methods")
    private var method: (id: String, library: MethodLibrary)?
    private var assistant: Assistant
    private var ended = false
    private var turn: Turn?

    fileprivate init(engine: Engine, review: DraftReview, baseConfig: AssistantConfig,
                     makeAssistant: @escaping (AssistantConfig) -> Assistant) {
        self.engine = engine
        self.review = review
        self.makeAssistant = makeAssistant
        self.baseConfig = baseConfig
        config = baseConfig
        assistant = makeAssistant(baseConfig)
    }

    func startMethod(_ id: String, in library: MethodLibrary) async throws {
        guard !ended else { throw AssistantSessionError.cancelled }
        guard turn == nil else { throw AssistantError.busy }
        let current = assistant, base = baseConfig
        let next = try await methodGate.value { try library.configuration(for: id, base: base) }.get()
        guard !ended, assistant === current, !Task.isCancelled else { throw AssistantSessionError.cancelled }
        guard turn == nil else { throw AssistantError.busy }
        config = next
        method = (id, library)
        resetHistory()
    }

    func startConversation() {
        guard !ended else { return }
        method = nil
        config = baseConfig
        resetHistory()
    }

    func saveAsMethod(in library: MethodLibrary, confirm: @MainActor (MethodDefinition) async throws -> Bool)
        async throws -> MethodRecord? {
        guard !ended else { throw AssistantSessionError.cancelled }
        guard turn == nil else { throw AssistantError.busy }
        let current = assistant
        let draft = try await current.draftMethod()
        guard !ended, assistant === current, !Task.isCancelled else { throw AssistantSessionError.cancelled }
        guard try await confirm(draft) else { return nil }
        guard !ended, assistant === current, !Task.isCancelled else { throw AssistantSessionError.cancelled }
        return try await methodGate.value { try library.saveConfirmed(draft) }.get()
    }

    var history: [ModelMessage] {
        get async {
            guard !ended else { return [] }
            let current = assistant
            let messages = await current.history
            return ended || assistant !== current ? [] : messages
        }
    }

    func send(_ text: String,
              progress: @escaping @Sendable (Assistant.Progress) async -> Void = { _ in }) async throws -> AssistantReply {
        guard !ended, !Task.isCancelled else { throw AssistantSessionError.cancelled }
        guard turn == nil else { throw AssistantError.busy }
        let id = UUID()
        let (results, response) = AsyncStream<TurnResult>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let task = Task { [weak self, assistant, method, methodGate] in
            let result: TurnResult
            do {
                if let method {
                    _ = try await methodGate.value { try method.library.requireEnabled(method.id) }.get()
                }
                try Task.checkCancellation()
                result = .success(try await assistant.send(text, progress: progress))
            } catch { result = .failure(error) }
            self?.finish(id, result)
        }
        turn = Turn(id: id, task: task, response: response)
        let result = await withTaskCancellationHandler {
            var messages = results.makeAsyncIterator()
            return await messages.next()
        } onCancel: {
            // 同步传给工作任务，下一次模型请求的取消检查才能看见。
            task.cancel()
        }
        guard !Task.isCancelled, let result else { throw AssistantSessionError.cancelled }
        return try result.get()
    }

    /// 调用方可以先返回，旧轮次的命令流直到工作任务退出才收尾。
    func waitForTurnToFinish() async { await turn?.task.value }

    fileprivate func end() {
        ended = true
        cancelTurn()
        review.stop()
    }

    fileprivate func resetHistory() {
        cancelTurn()
        assistant = makeAssistant(config)
    }

    private func cancelTurn() {
        // 等待方先回，旧任务退出前继续占着轮次，避免两条命令流并发操作同一份草稿。
        turn?.task.cancel()
        turn?.response.finish()
    }

    private func finish(_ id: UUID, _ result: TurnResult) {
        guard let active = turn, active.id == id else { return }
        turn = nil
        active.response.yield(result)
        active.response.finish()
    }
}

private struct ConfiguredModel: ModelClient {
    let preferences: AssistantPreferences
    let keys: any KeyStore
    let transport: any HTTPTransport

    func send(_ request: ModelRequest) async throws -> ModelResponse {
        let config = await configuration()
        let client = AnthropicClient(config: config, transport: transport) {
            try Task.checkCancellation()
            guard let key = try await keys.apiKey() else { throw ModelError.missingKey }
            try Task.checkCancellation()
            return key
        }
        return try await client.send(request)
    }

    @MainActor
    private func configuration() -> AnthropicConfig {
        var config = AnthropicConfig()
        config.model = preferences.modelName
        config.fallbacks = preferences.fallbacks
        return config
    }
}
