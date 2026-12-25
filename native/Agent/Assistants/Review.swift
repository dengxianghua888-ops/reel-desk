// 评审模式：评审助手读工程（可以取画面），逐条出意见；每条意见能「试做」，也能「忽略」。
//
// - 评审：`Assistant` 循环（同一套模型客户端、同意、密钥），执行者 `agent:<助手 id>·评审`，工具只留定义里的
//   只读那几个，外加进程内的 add_review_comment：模型每发现一处问题交一条，当场核对（时间码、看到了什么、
//   依据哪条规则、把握高中低、建议怎么改），不合格回错误让它改。
// - 试做：一条意见一个草稿。还是这个执行者，按这条意见改（工具是定义里的，去掉 propose），改完由这里
//   提交成一条建议，标题带意见 id 和依据（给人看的；记忆不从标题解析规则）；用户可以分别采用。上次试做没交成
//   留下的草稿先丢掉。
// - 意见和草稿的对应：意见里记着草稿 id（`comment.draft`），反查用 `comment(forDraft:)`；采用了没有、过期了
//   没有，`state(of:)` 现读内核的草稿状态，什么时候重读看草稿事件（`touched(by:)`）。给了 `store`（作品目录下的
//   ReviewStore）就在每次加意见、试做、忽略后整份存下来；`init(record:)` 恢复。试做拿到草稿 id 先写「草稿 → 板」指针、存好「意见 → 草稿」，再提交（开着
//   自动采用时提交就采用了）：记忆账本按指针只读这一块板查规则。
// - 忽略不在日志里：忽略时记进这个作品的记忆账本（Memory/Ledger.swift）；忽略过又试做了就减回去。账本按
//   「板 id/意见 id」只算一次，先记账本再存评审记录：两个文件中间失败了，再点一次、或在恢复的板上再操作，都能对上。
// - 同一条意见丢了草稿再试做，之前的草稿 id 留在 `earlierDrafts` 里：记忆扫描到那次丢弃时还能查到规则。
// - 用户确认过的规则（`rules`，从 `AssistantLibrary.memory(of:)` 取）接在角色说明后面；没确认的候选不影响评审。
// - 评审时同意过的范围，试做时不再问（同一个评审板）。
// - 一次评审、一次试做从头到尾拿着执行者租约（Assistant/Lease.swift）：同一个评审助手的另一块板这时评审或试做，
//   报「这个助手正在忙」，不会两块板写进同一个草稿。
import Foundation
import Kernel

public struct ReviewComment: Codable, Sendable, Equatable {
    public enum Confidence: String, Codable, Sendable, CaseIterable {
        case high, medium, low
    }

    /// 评审板里唯一：c1、c2……
    public var id: String
    /// 时间线上的位置（flick）；`end` 有值时是一段。
    public var at: Ticks
    public var end: Ticks?
    /// 看到了什么。
    public var observation: String
    /// 依据哪条规则。
    public var rule: String
    public var confidence: Confidence
    /// 建议怎么改。
    public var suggestion: String
    /// 试做开出的草稿（最近一次）。
    public var draft: Int64?
    public var ignored = false
    /// 之前试做过、丢掉后重试前的草稿，按先后。
    public var earlierDrafts: [Int64]?

    /// 这条意见试做开过的全部草稿，最近的在最后。
    public var drafts: [Int64] { (earlierDrafts ?? []) + (draft.map { [$0] } ?? []) }
}

/// 一条意见现在怎样。
public enum CommentState: Equatable, Sendable {
    case open
    case ignored
    /// 试做过：草稿的状态（pending 待采用、adopted 已采用、discarded 丢了）；`stale` 为真表示过期、采用不了。
    case tried(draft: Int64, status: DraftStatus, stale: Bool)
}

/// 一次评审的全部意见，存起来、以后恢复。
public struct ReviewRecord: Codable, Sendable, Equatable {
    /// 评审板 id，也是存储的文件名。
    public var board: String
    public var reviewer: AssistantDefinition
    public var comments: [ReviewComment]
}

public enum ReviewError: Error, Equatable, CustomStringConvertible, LocalizedError {
    case busy
    case unknownComment(String)
    case notReviewer(String)
    /// 定义还没保存（没有 id）。
    case unsaved(String)
    /// 这条已经试做过，草稿还在（待采用或已采用）；丢掉了才能再试。
    case alreadyTried(String, draft: Int64)
    /// 试做完草稿里没有改动（模型的话附上）。
    case noChange(String)

    public var description: String {
        switch self {
        case .busy: return "评审还在进行，等它做完"
        case .unknownComment(let id): return "没有这条意见：\(id)"
        case .notReviewer(let n): return "「\(n)」不是评审助手"
        case .unsaved(let n): return "「\(n)」还没保存，确认保存后才能评审"
        case .alreadyTried(let id, let d): return "意见 \(id) 已经试做过（草稿 \(d)）；要重试先丢掉那个草稿"
        case .noChange(let m): return "试做没有改动" + (m.isEmpty ? "" : "：\(m)")
        }
    }

    public var errorDescription: String? { description }
}

public actor ReviewBoard {
    public nonisolated let reviewer: AssistantDefinition
    /// `agent:<助手 id>·评审`。
    public nonisolated let actor: String
    /// 评审板 id（r- 开头）。
    public nonisolated let id: String
    public private(set) var comments: [ReviewComment]
    private let rules: [String]
    private let store: ReviewStore?
    private let model: any ModelClient
    private let tools: AgentTools
    private let consent: any ConsentGate
    private let log: @Sendable (String) -> Void
    private var granted: Set<DataScope> = []
    private var busy = false

    /// `rules` 是用户确认过的规则；`store` 不给就不存（只在内存里）。
    public init(reviewer: AssistantDefinition, model: any ModelClient, tools: AgentTools, consent: any ConsentGate,
                rules: [String] = [], store: ReviewStore? = nil, log: @escaping @Sendable (String) -> Void = { _ in }) throws {
        try self.init(board: "r-" + UUID().uuidString.prefix(8).lowercased(), reviewer: reviewer, comments: [], model: model,
                      tools: tools, consent: consent, rules: rules, store: store, log: log)
    }

    public init(record: ReviewRecord, model: any ModelClient, tools: AgentTools, consent: any ConsentGate,
                rules: [String] = [], store: ReviewStore? = nil, log: @escaping @Sendable (String) -> Void = { _ in }) throws {
        try self.init(board: record.board, reviewer: record.reviewer, comments: record.comments, model: model, tools: tools,
                      consent: consent, rules: rules, store: store, log: log)
    }

    private init(board: String, reviewer: AssistantDefinition, comments: [ReviewComment], model: any ModelClient,
                 tools: AgentTools, consent: any ConsentGate, rules: [String], store: ReviewStore?,
                 log: @escaping @Sendable (String) -> Void) throws {
        guard reviewer.kind == .reviewer else { throw ReviewError.notReviewer(reviewer.name) }
        guard !reviewer.id.isEmpty else { throw ReviewError.unsaved(reviewer.name) }
        self.reviewer = reviewer
        actor = reviewer.reviewActor
        id = board
        self.comments = comments
        self.rules = rules
        self.store = store
        self.model = model
        self.tools = tools
        self.consent = consent
        self.log = log
    }

    public func record() -> ReviewRecord { ReviewRecord(board: id, reviewer: reviewer, comments: comments) }

    /// 评审一遍，回这一遍新出的意见。
    public func review(_ request: String = "请评审这个工程。") async throws -> [ReviewComment] {
        try begin()
        defer { busy = false }
        let lease = try tools.leases.acquire(actor, name: reviewer.name)
        defer { lease.release() }
        let before = comments.count
        var config = baseConfig(lease)
        config.tools = Set(reviewer.tools).intersection(AssistantDefinition.readTools)
        config.system = "你是「\(reviewer.name)」，现在做评审。\(reviewer.instructions)\n\n"
            + AssistantDefinition.rulesSection(rules) + Self.reviewRules
        config.localTools = [LocalTool(name: "add_review_comment", description: "交一条评审意见。",
                                       inputSchema: Self.commentSchema) { [weak self] input in
            guard let self else { return .failure("评审已经结束") }
            return await self.add(input)
        }]
        do { try await run(config, request) } catch {
            try? persist()
            throw error
        }
        try persist()
        return Array(comments[before...])
    }

    /// 试做一条意见：开一个草稿按它改，改完提交成一条建议。
    public func trial(_ id: String) async throws -> DraftOutcome {
        try begin()
        defer { busy = false }
        guard let i = comments.firstIndex(where: { $0.id == id }) else { throw ReviewError.unknownComment(id) }
        let lease = try tools.leases.acquire(actor, name: reviewer.name)
        defer { lease.release() }
        let endpoint = tools.endpoint
        // 试做过、草稿还在：待采用、已采用，或交了但冲突了（开着、带冲突）。开着又没冲突的是上次没交成的残留，
        // 下面当残留丢掉重来。
        if let d = comments[i].draft, let view = try await endpoint.draft(d),
           view.status == .pending || view.status == .adopted || (view.status == .open && !view.conflicts.isEmpty) {
            throw ReviewError.alreadyTried(id, draft: d)
        }
        try await setIgnored(i, false)  // 用户要试做：不再算忽略
        if let leftover = await endpoint.openDraft(of: actor) { try await endpoint.discardDraft(leftover, actor: actor) }
        let c = comments[i]
        var config = baseConfig(lease)
        config.tools = Set(reviewer.tools).subtracting(["propose"])
        config.system = "你是「\(reviewer.name)」。\(reviewer.instructions)\n\n" + AssistantDefinition.rulesSection(rules)
            + Self.trialRules + Assistant.defaultSystem
        let reply = try await run(config, """
            按这条评审意见改，只改这一处：
            位置：\(c.at)\(c.end.map { " 到 \($0)" } ?? "")（flick）
            看到了：\(c.observation)
            依据：\(c.rule)
            建议：\(c.suggestion)
            """)
        guard let draft = await endpoint.openDraft(of: actor) else { throw ReviewError.noChange(reply.text) }
        // 提交之前先存好「草稿 → 板」指针和「意见 → 草稿」：开着自动采用时提交就采用了，记忆扫描随时可能看到。
        try store?.point(draft: draft, to: self.id)
        if let old = comments[i].draft { comments[i].earlierDrafts = (comments[i].earlierDrafts ?? []) + [old] }
        comments[i].draft = draft
        try persist()
        let outcome = try await endpoint.propose(actor: actor,
                                                 title: "试做 \(id)：\(c.suggestion.prefix(40))（依据：\(c.rule.prefix(20))）").outcome
        log("试做 \(id)：草稿 \(comments[i].draft ?? 0)")
        return outcome
    }

    /// 忽略一条意见：忽略也是一种取舍，记进记忆账本。重复调用不重复计。
    public func ignore(_ id: String) async throws {
        guard let i = comments.firstIndex(where: { $0.id == id }) else { throw ReviewError.unknownComment(id) }
        try await setIgnored(i, true)
    }

    public func comment(forDraft draft: Int64) -> ReviewComment? { comments.first { $0.drafts.contains(draft) } }

    /// 一批草稿事件（`DraftWatch`）之后要重取 `state(of:)` 的意见：最近一次试做的草稿在这批里的。
    public func touched(by r: DraftReread) -> [String] { comments.filter { $0.draft.map(r.covers) ?? false }.map(\.id) }

    public func state(of id: String) async throws -> CommentState {
        guard let c = comments.first(where: { $0.id == id }) else { throw ReviewError.unknownComment(id) }
        if let d = c.draft, let view = try await tools.endpoint.draft(d) {
            return .tried(draft: d, status: view.status, stale: !view.conflicts.isEmpty)
        }
        return c.ignored ? .ignored : .open
    }

    // MARK: 内部

    private func begin() throws {
        guard !busy else { throw ReviewError.busy }
        busy = true
    }

    private func persist() throws { try store?.save(record()) }

    /// 先记账本（只算一次），再改意见、存评审记录。
    private func setIgnored(_ i: Int, _ on: Bool) async throws {
        if let store {
            try await MemoryLedger.at(store.workDirectory).setIgnored(id + "/" + comments[i].id, on, actor: actor,
                                                                      rule: comments[i].rule)
        }
        comments[i].ignored = on
        try persist()
    }

    private func baseConfig(_ lease: ActorLease) -> AssistantConfig {
        var config = AssistantConfig(definition: reviewer)  // 系统提示由评审、试做各自换掉（带上 rules）
        config.actor = actor
        config.lease = lease
        config.granted = granted
        return config
    }

    @discardableResult
    private func run(_ config: AssistantConfig, _ text: String) async throws -> AssistantReply {
        let assistant = Assistant(model: model, tools: tools, consent: consent, config: config, log: log)
        do {
            let reply = try await assistant.send(text)
            granted.formUnion(await assistant.granted)
            return reply
        } catch {
            granted.formUnion(await assistant.granted)
            throw error
        }
    }

    private func add(_ input: JSONValue) -> ToolResult {
        var problems: [String] = []
        let at = input["at"]?.intValue
        let end = input["end"]?.intValue
        if at == nil || at! < 0 { problems.append("at 要是不小于 0 的整数 flick") }
        if let end, let at, end < at { problems.append("end 不能早于 at") }
        func text(_ key: String) -> String {
            let s = input[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if s.isEmpty { problems.append("\(key) 不能空") }
            return s
        }
        let observation = text("observation"), rule = text("rule"), suggestion = text("suggestion")
        let confidence = ReviewComment.Confidence(rawValue: input["confidence"]?.stringValue ?? "")
        if confidence == nil { problems.append("confidence 只能是 high、medium、low") }
        guard problems.isEmpty, let at, let confidence else { return .failure("这条意见没收：" + problems.joined(separator: "；")) }
        let id = "c\(comments.count + 1)"
        comments.append(ReviewComment(id: id, at: at, end: end, observation: observation, rule: rule,
                                      confidence: confidence, suggestion: suggestion))
        return .ok(["id": .string(id)])
    }

    static let reviewRules = """
        评审规则：
        - 只读，不改工程。先 read_project 看结构；要看画面用 read_frame（source 填 project）。
        - 时间都是整数 flick，1 秒 = \(TimeBase.perSecond) flick。
        - 每发现一处问题调一次 add_review_comment：at（和 end）是时间线上的位置；observation 写看到了什么；\
        rule 写依据哪条规则；confidence 写把握 high、medium、low；suggestion 写具体怎么改，要能照着改。
        - 只报看到的问题，不编；没有问题就说没有。看完用一两句话总结。
        - 工程数据发给你要用户同意。用户没同意的部分不会给你：不要反复要。
        """

    static let trialRules = """
        现在按一条评审意见试做：改动进你的草稿，只改这条意见说的地方；改完就停，不要调 propose，应用会替你\
        提交成一条建议。草稿到了 \(StoreOptions.draftMaxSteps) 步的上限也停在那里，说清还差什么。

        通用规则：

        """

    static let commentSchema: JSONValue = [
        "type": "object", "additionalProperties": false,
        "required": ["at", "observation", "rule", "confidence", "suggestion"],
        "properties": [
            "at": ["type": "integer", "minimum": 0], "end": ["type": "integer", "minimum": 0],
            "observation": ["type": "string"], "rule": ["type": "string"],
            "confidence": ["type": "string", "enum": ["high", "medium", "low"]], "suggestion": ["type": "string"],
        ],
    ]
}
