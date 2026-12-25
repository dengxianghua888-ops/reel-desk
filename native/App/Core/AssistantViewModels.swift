import Agent
import Combine
import Foundation
import Kernel
import Workers

@MainActor
final class AssistantPaneModel: ObservableObject {
    struct Row: Identifiable {
        let id = UUID()
        let text: String
        let note: Bool
    }

    @Published var prompt = ""
    var threeVersions = false
    private weak var activeComparison: ThreeVersions?
    @Published var selectedMethod = ""
    @Published var parameterMethod: MethodDefinition?
    @Published var parameters: [String] = []
    @Published private(set) var activeMethod: MethodDefinition?
    private var hasSent = false
    var canSaveMethod: Bool { hasSent && !busy }
    var canUseMethod: Bool { service.session != nil && !busy }
    @Published private(set) var rows: [Row] = []
    @Published private(set) var runningTool: String?
    @Published private var stage: Transcriber.Stage?
    /// 忙的时候最下面那一行。
    var activity: String {
        if runningTool == "transcribe", let stage { return "正在转写：\(stage.title)" }
        return runningTool.map { "正在执行 \($0)" } ?? "助手正在处理…"
    }
    @Published private var turn: Task<Void, Never>?
    private var generation = UUID()
    private let service: AssistantService
    var busy: Bool { turn != nil }
    var canSend: Bool { service.session != nil && !busy && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    init(_ service: AssistantService, stages: TranscriptionService.Stages = TranscriptionService.appStages) {
        self.service = service
        stages.receive(on: DispatchQueue.main).assign(to: &$stage)
        service.onConversationReset = { [weak self] keepMethod in self?.reset(keepMethod: keepMethod) }
    }
    @discardableResult
    func send(comparison: ThreeVersions? = nil, selection: TeamSelection = .clips([]), at time: Ticks = 0) -> Task<Void, Never>? {
        guard canSend, let session = service.session else { return nil }
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if threeVersions, let comparison {
            guard let id = comparison.begin() else {
                add("请先采用一版或丢掉当前比较")
                return nil
            }
            activeComparison = comparison
            let generation = self.generation
            prompt = ""
            add("你：\(text)", note: false)
            turn = Task { [weak self, service] in
                var result: TeamResult?
                do {
                    let output = try await service.runThree(text, selection: selection, engine: comparison.engine)
                    result = output
                    try Task.checkCancellation()
                    try await comparison.complete(id, output, at: time)
                } catch {
                    if Task.isCancelled { comparison.cancel() } else { comparison.fail(id, Self.explain(error)) }
                }
                if Task.isCancelled, let result {
                    await comparison.engine.discardCancelledComparison(result)
                }
                if let self, self.generation == generation {
                    activeComparison = nil
                    turn = nil
                }
            }
            return turn
        }
        let id = generation
        prompt = ""
        hasSent = true
        add("你：\(text)", note: false)
        turn = Task { [weak self] in
            do {
                let reply = try await session.send(text) { [weak self] progress in
                    await self?.record(progress, for: id)
                }
                guard let self, generation == id else { return }
                if !reply.text.isEmpty { add("助手：\(reply.text)", note: false) }
                switch reply.stopReason {
                case "refusal": add("模型拒绝了这次请求。")
                case "max_tokens": add("这次回复太长，未能说完。")
                case "max_rounds": add("这轮步骤太多，助手先停下了。")
                default: break
                }
            } catch {
                guard let self, generation == id else { return }
                add(Task.isCancelled ? "已停止这一轮" : Self.explain(error))
            }
            guard let self, generation == id else { return }
            runningTool = nil
            turn = nil
        }
        return turn
    }
    func useMethod(_ methodID: String, values: [String], in library: MethodLibraryModel) async {
        guard canUseMethod, let session = service.session,
              let chosen = library.enabledMethods.first(where: { $0.id == methodID }) else { return }
        let values = values.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard values.count == chosen.parameters.count, values.allSatisfy({ !$0.isEmpty }) else { return }
        let id = generation
        let task = Task {
            defer { if generation == id { turn = nil } }
            do {
                try await session.startMethod(methodID, in: library.library)
                turn = nil
                reset()
                activeMethod = chosen
                prompt = zip(chosen.parameters, values).map { "\($0.name)：\($1)" }.joined(separator: "\n")
            } catch {
                if generation == id { add(Task.isCancelled ? "已停止这一轮" : Self.explain(error)) }
            }
        }
        turn = task
        await task.value
    }

    func newConversation() {
        guard !busy else { return }
        service.session?.startConversation()
        reset()
    }

    @discardableResult
    func saveMethod(in library: MethodLibraryModel, confirm: @escaping @MainActor (MethodDefinition) async throws -> Bool)
        -> Task<Void, Never>? {
        guard canSaveMethod, let session = service.session else { return nil }
        let id = generation
        turn = Task {
            defer { if generation == id { turn = nil } }
            do {
                if let saved = try await session.saveAsMethod(in: library.library, confirm: confirm) {
                    await library.refresh()
                    if generation == id { add("已存成方法：\(saved.definition.name)") }
                }
            } catch {
                if generation == id { add(Task.isCancelled ? "已停止这一轮" : Self.explain(error)) }
            }
        }
        return turn
    }

    func stop() {
        if let activeComparison, !activeComparison.running { return }
        turn?.cancel()
        activeComparison?.cancel()
    }
    private func reset(keepMethod: Bool = false) {
        generation = UUID()
        stop()
        activeComparison = nil
        turn = nil
        runningTool = nil
        rows = []
        if !keepMethod { activeMethod = nil }
        parameterMethod = nil
        hasSent = false
        prompt = ""
    }
    private func add(_ text: String, note: Bool = true) { rows.append(Row(text: text, note: note)) }
    private func record(_ progress: Assistant.Progress, for id: UUID) {
        guard generation == id, turn?.isCancelled == false else { return }
        switch progress {
        case .running(let name): runningTool = name
        case .finished(let step):
            let withheld = step.withheld.map(\.title).joined(separator: "、")
            add("\(step.name) · \(step.isError ? "失败" : "成功")" + (withheld.isEmpty ? "" : "\n未发送：\(withheld)"))
            runningTool = nil
        case .fallback(let model): add("原模型拒绝了请求，已换用 \(model) 继续。")
        }
    }

    private static func explain(_ error: any Error) -> String {
        if let model = error as? ModelError {
            switch model {
            case .missingKey: return "请先到设置填写模型服务密钥。"
            case .http(let status, _, _, _) where status == 401 || status == 403:
                return "模型服务未接受密钥，请到设置检查密钥。"
            case .http(let status, _, _, _) where status == 429: return "请求太频繁或额度不足，请稍后再试或检查额度。"
            case .http(let status, _, _, _): return "模型服务请求失败（\(status)），请检查模型名或稍后再试。"
            case .transport: return "连不上模型服务，请检查网络后重试。"
            case .badResponse: return "模型服务回复异常，请稍后再试。"
            case .insecureEndpoint: return "模型服务地址不安全，本次请求未发送。"
            }
        }
        return (error as? LocalizedError)?.errorDescription ?? "这轮没有完成，请稍后再试。"
    }
}

@MainActor
final class AssistantSettingsModel: ObservableObject {
    @Published var keyInput = ""
    @Published private(set) var keyStatus = "正在检查密钥…"
    @Published private(set) var updatingKey = false
    @Published private(set) var transcriptionStatus = ""
    private let service: AssistantService

    init(_ service: AssistantService) { self.service = service }

    func refreshKey() async { await updateKey {} }
    func saveKey() async {
        let key = keyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty { await changeKey(key) }
    }
    func deleteKey() async { await changeKey(nil) }
    private func changeKey(_ key: String?) async {
        keyInput = ""
        await updateKey { try await service.setKey(key) }
    }
    func clearAlways(_ scope: DataScope) { service.clearAlways(scope) }
    func configureTranscription(_ folder: URL, library: String, gate: FileGate) async {
        transcriptionStatus = "正在核对…"
        switch await gate.value({ try TranscriptionSetup.save(folder: folder, library: library) }) {
        case .success: transcriptionStatus = "已保存转写环境。"
        case .failure(let error): transcriptionStatus = error.localizedDescription
        }
    }
    private func updateKey(_ write: () async throws -> Void) async {
        guard !updatingKey else { return }
        updatingKey = true
        defer { updatingKey = false }
        do {
            try await write()
            keyStatus = try await service.hasKey() ? "已设置" : "未设置"
        } catch {
            keyStatus = (error as? LocalizedError)?.errorDescription ?? "无法访问密钥，请检查钥匙串后重试。"
        }
    }
}
