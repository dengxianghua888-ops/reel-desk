// 编剧和分镜链（S21 第二版）：一句「要做什么片子」→ 编剧出稿 → 分镜按稿出镜头表 → 分镜对着登记过的素材给每个
// 镜头找一段，找不到的列成缺口清单。
//
// - 编剧、分镜是策划（`AssistantDefinition.Kind.planner`）：只读，不改工程，不给 propose。产出不是建议，是交给
//   链条的稿子、镜头表、配素材的结果：模型用进程内工具交（submit_script、submit_shots、submit_footage），当场核对，
//   不合格回错误让它改。每步跑的还是 `Assistant` 循环：同一套模型客户端、同意、租约（执行者 `agent:<助手 id>`）。
// - 一步一步来，每步做完整份存下来（`ChainStore`，<作品目录>/agent/chains/<链 id>.json，先写临时文件、落盘、
//   再改名，见 AtomicFile.swift）；`StoryChain(record:)` 重开接着做。重写稿子作废后面的镜头表和配素材，重出镜头
//   表作废配素材。
// - 找素材用 read_assets 一页一页读（每页 limit 条，接着读用 next），不一次读全部素材；核对模型交来的素材 id 只按
//   id 查工程的素材表，花费跟镜头数走。素材路径要用户同意才发给模型；没同意的，模型只看得到 id 和时长。
// - 同意过的范围，这条链后面的步骤不再问（和评审板一样）。
import Foundation
import Kernel

/// 稿子：标题，加分段要说的话。
public struct Script: Codable, Sendable, Equatable {
    public struct Beat: Codable, Sendable, Equatable {
        /// b1、b2……
        public var id: String
        public var text: String
        public var seconds: Double
    }

    public var title: String
    public var beats: [Beat]
}

/// 镜头表里的一个镜头；配过素材后带上用哪段素材（没有就是缺口）和说明。
public struct Shot: Codable, Sendable, Equatable {
    /// s1、s2……
    public var id: String
    /// 对着稿子的哪一段。
    public var beat: String
    /// 要什么画面。
    public var visual: String
    public var seconds: Double
    public var asset: String?
    /// 为什么选这段；缺口写缺什么、怎么补。
    public var note: String?
}

public struct ChainRecord: Codable, Sendable, Equatable {
    /// 链 id（k- 开头），也是存储的文件名。
    public var id: String
    public var request: String
    public var writer: AssistantDefinition
    public var storyboarder: AssistantDefinition
    public var script: Script?
    public var shots: [Shot]?
    /// 配过素材了：`shots` 里的 asset、note 是那一步填的。
    public var footageChecked = false

    /// 缺口清单：配过素材、没有可用素材的镜头。
    public var gaps: [Shot] { footageChecked ? (shots ?? []).filter { $0.asset == nil } : [] }
}

public enum ChainError: Error, Equatable, CustomStringConvertible, LocalizedError {
    case busy
    case notPlanner(String)
    case unsaved(String)
    case emptyRequest
    /// 前一步还没做（缺稿子、缺镜头表）。
    case missing(String)
    /// 模型没交出合格的结果（附上它最后说的话）。
    case noOutput(String)

    public var description: String {
        switch self {
        case .busy: return "这条链还在跑，等它做完"
        case .notPlanner(let n): return "「\(n)」不是策划助手：编剧和分镜只读、不改工程"
        case .unsaved(let n): return "「\(n)」还没保存，确认保存后才能用"
        case .emptyRequest: return "先说要做什么片子"
        case .missing(let what): return "还没有\(what)，先做前一步"
        case .noOutput(let m): return "模型没交出结果" + (m.isEmpty ? "" : "：\(m)")
        }
    }

    public var errorDescription: String? { description }
}

/// 链的存储：每条链一个文件，<作品目录>/agent/chains/<链 id>.json。
public struct ChainStore: Sendable {
    public static let format = "editing-agent/chain"
    public static let version = 1
    public let workDirectory: String
    public var directory: String { workDirectory + "/agent/chains" }

    public init(workDirectory: String) { self.workDirectory = workDirectory }
    public init(library: Library, project id: String) { self.init(workDirectory: library.projectDirectory(id)) }

    public func save(_ record: ChainRecord) throws {
        guard !record.id.isEmpty, !record.id.contains("/"), !record.id.hasPrefix(".") else {
            throw MemoryError.io("链 id 不能当文件名：\(record.id)")
        }
        try Self.wrap { try AtomicFile.write(try AtomicFile.encode(File(record: record)), to: path(record.id)) }
    }

    public func load(_ id: String) throws -> ChainRecord? {
        try Self.wrap {
            guard let (_, data) = try AtomicFile.read(path(id), format: Self.format, maxVersion: Self.version) else { return nil }
            return try AtomicFile.decode(File.self, data).record
        }
    }

    /// 这个作品的全部链，按 id。
    public func all() throws -> [ChainRecord] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
        return try names.filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }.sorted()
            .compactMap { try load(String($0.dropLast(".json".count))) }
    }

    private func path(_ id: String) -> String { directory + "/" + id + ".json" }

    private struct File: Codable {
        var format = ChainStore.format
        var version = ChainStore.version
        var record: ChainRecord
    }

    private static func wrap<T>(_ body: () throws -> T) throws -> T {
        do { return try body() } catch let e as StoredFileError { throw MemoryError(e) }
    }
}

public actor StoryChain {
    public nonisolated let id: String
    public private(set) var record: ChainRecord
    private let rules: [String: [String]]
    private let store: ChainStore?
    private let model: any ModelClient
    private let tools: AgentTools
    private let consent: any ConsentGate
    private let log: @Sendable (String) -> Void
    private var granted: Set<DataScope> = []
    private var busy = false

    /// `rules` 是各助手用户确认过的规则（按助手 id）；`store` 不给就不存（只在内存里）。
    public init(request: String, writer: AssistantDefinition = BuiltinAssistants.writer,
                storyboarder: AssistantDefinition = BuiltinAssistants.storyboarder, model: any ModelClient, tools: AgentTools,
                consent: any ConsentGate, rules: [String: [String]] = [:], store: ChainStore? = nil,
                log: @escaping @Sendable (String) -> Void = { _ in }) throws {
        let request = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !request.isEmpty else { throw ChainError.emptyRequest }
        try self.init(record: ChainRecord(id: "k-" + UUID().uuidString.prefix(8).lowercased(), request: request,
                                          writer: writer, storyboarder: storyboarder),
                      model: model, tools: tools, consent: consent, rules: rules, store: store, log: log)
    }

    public init(record: ChainRecord, model: any ModelClient, tools: AgentTools, consent: any ConsentGate,
                rules: [String: [String]] = [:], store: ChainStore? = nil,
                log: @escaping @Sendable (String) -> Void = { _ in }) throws {
        for d in [record.writer, record.storyboarder] {
            guard d.kind == .planner else { throw ChainError.notPlanner(d.name) }
            guard !d.id.isEmpty else { throw ChainError.unsaved(d.name) }
        }
        id = record.id
        self.record = record
        self.rules = rules
        self.store = store
        self.model = model
        self.tools = tools
        self.consent = consent
        self.log = log
    }

    /// 第 1 步：编剧出稿。`note` 是用户对上一稿的意见。重写作废镜头表和配素材。
    public func write(_ note: String? = nil) async throws -> Script {
        try begin()
        defer { busy = false }
        var text = "要做的片子：\(record.request)"
        if let note {
            if let old = record.script { text += "\n\n上一稿：\n\(Self.describe(old))" }
            text += "\n\n用户的意见：\(note)"
        }
        let got: Script = try await run(record.writer, text, ChainSteps.scriptTool, ChainSteps.writeRules) { input in
            ChainSteps.script(input)
        }
        var next = record
        next.script = got
        next.shots = nil
        next.footageChecked = false
        try commit(next)
        return got
    }

    /// 第 2 步：分镜按稿子出镜头表。重出作废配素材。
    public func storyboard() async throws -> [Shot] {
        try begin()
        defer { busy = false }
        guard let script = record.script else { throw ChainError.missing("稿子") }
        let got: [Shot] = try await run(record.storyboarder, "按这份稿子出镜头表：\n\(Self.describe(script))",
                                        ChainSteps.shotsTool, ChainSteps.storyboardRules) { input in
            ChainSteps.shots(input, script: script)
        }
        var next = record
        next.shots = got
        next.footageChecked = false
        try commit(next)
        return got
    }

    /// 第 3 步：对着登记过的素材给每个镜头找一段；回缺口清单。
    public func findFootage() async throws -> [Shot] {
        try begin()
        defer { busy = false }
        guard let shots = record.shots else { throw ChainError.missing("镜头表") }
        let endpoint = tools.endpoint
        let got: [Shot] = try await run(record.storyboarder, "给这些镜头配素材：\n\(Self.describe(shots))",
                                        ChainSteps.footageTool, ChainSteps.footageRules) { input in
            let assets = await endpoint.currentState().document.assets
            return ChainSteps.footage(input, shots: shots) { assets[$0] != nil }
        }
        var next = record
        next.shots = got
        next.footageChecked = true
        try commit(next)
        return next.gaps
    }

    // MARK: 内部

    private func begin() throws {
        guard !busy else { throw ChainError.busy }
        busy = true
    }

    /// 先存下来再换：存不下就报错，内存里还是上一步的样子，和盘上一致。
    private func commit(_ next: ChainRecord) throws {
        try store?.save(next)
        record = next
    }

    /// 跑一步：只给读取工具，加上交结果的那个进程内工具；模型说完了还没交上合格的，提醒一次，还没有就报错。
    private func run<T: Sendable>(_ who: AssistantDefinition, _ text: String, _ tool: (name: String, schema: JSONValue),
                                  _ stepRules: String,
                                  check: @escaping @Sendable (JSONValue) async -> Result<T, ChainSteps.Rejected>)
        async throws -> T {
        let lease = try tools.leases.acquire(who.actor, name: who.name)
        defer { lease.release() }
        let box = ChainBox<T>()
        var config = AssistantConfig(definition: who, rules: rules[who.id] ?? [])
        config.lease = lease
        config.granted = granted
        config.tools = Set(who.tools).intersection(AssistantDefinition.readTools)
        config.system = "你是「\(who.name)」。\(who.instructions)\n\n" + AssistantDefinition.rulesSection(rules[who.id] ?? [])
            + stepRules + ChainSteps.commonRules
        config.localTools = [LocalTool(name: tool.name, description: "交这一步的结果。", inputSchema: tool.schema) { input in
            switch await check(input) {
            case .success(let value):
                await box.set(value)
                return .ok(["ok": true])
            case .failure(let rejected): return .failure("没收：" + rejected.problems.joined(separator: "；"))
            }
        }]
        let assistant = Assistant(model: model, tools: tools, consent: consent, config: config, log: log)
        let reply: AssistantReply
        do {
            var r = try await assistant.send(text)
            if await box.value == nil { r = try await assistant.send("请用 \(tool.name) 把结果交上来。") }
            reply = r
        } catch {
            granted.formUnion(await assistant.granted)
            throw error
        }
        granted.formUnion(await assistant.granted)
        guard let value = await box.value else { throw ChainError.noOutput(reply.text) }
        log("\(who.name) 交了 \(tool.name)")
        return value
    }

    static func describe(_ script: Script) -> String {
        "标题：\(script.title)\n" + script.beats.map { "\($0.id)（约 \(format($0.seconds)) 秒）：\($0.text)" }
            .joined(separator: "\n")
    }

    static func describe(_ shots: [Shot]) -> String {
        shots.map { "\($0.id)（对着 \($0.beat)，约 \(format($0.seconds)) 秒）：\($0.visual)" }.joined(separator: "\n")
    }

    static func format(_ seconds: Double) -> String {
        seconds.rounded() == seconds ? String(Int(seconds)) : String(format: "%.1f", seconds)
    }
}

/// 交来的结果先放这里，一步跑完再取。
actor ChainBox<T: Sendable> {
    private(set) var value: T?
    func set(_ v: T) { value = v }
}
