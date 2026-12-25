// 组队：普通组队交独立建议。显式「出三版」以固定选区和基线起草，通过内核比较轮交人工选版。
//
// - 跑几版就是 `members` 有几个，最多 `Team.maxVersions`（3）。三版并发，模型花费是单独跑一次的三倍。同一个助手
//   出三版时，每个成员带一句不同的思路（`angle`）。
// - 每一版和单独跑一样过同一道关：自己的执行者、租约、草稿（每个执行者最多一个打开的），同意走同一个 ConsentGate。
//   这一轮共用一次同意（`RoundConsent`）：三版同时要同一个范围时只问用户一次，拒绝过的这一轮不再问。
// - 执行者 `agent:<助手 id>/team-<轮号>/<n>of<N>`：带上轮号，认得出哪几份草稿是同一轮的兄弟版；带上一共几版，记忆
//   账本才知道这一轮什么时候定完。起名、认名只在 `TeamActor` 这一处，别处都调它。
// - 普通组队各版改完不自己 propose，跑完以后由这里按版本顺序提交。开着自动采用时每一版交上来就采用：
//   开跑前看一眼，开着就不跑（不花模型钱）；开跑后用户才打开的，按每次提交的结果判断——交上去就采用了，或者排着
//   队等采用（提交后自动采用开着），后面没交的不再交，由各自的执行者丢掉（自己丢的不进记忆）。
// - 比较轮由内核在用户选版时关掉兄弟版。记忆账本把这些记成「没被选上」，不算否决（Memory/Ledger.swift）。
import Foundation
import Kernel

/// 组队的执行者名字：起名、认名都在这里。
public enum TeamActor {
    public struct Parts: Sendable, Equatable {
        public var assistant: String
        public var round: String
        /// 第几版，从 1 数。
        public var index: Int
        /// 这一轮一共几版。
        public var total: Int

        public init(assistant: String, round: String, index: Int, total: Int) {
            self.assistant = assistant
            self.round = round
            self.index = index
            self.total = total
        }
    }

    static let marker = "/team-"

    public static func make(assistant: String, round: String, index: Int, total: Int) -> String {
        "agent:\(assistant)\(marker)\(round)/\(index)of\(total)"
    }

    /// 不是组队执行者（或格式不对）回 nil。
    public static func parse(_ actor: String) -> Parts? {
        guard actor.hasPrefix("agent:"), let mark = actor.range(of: marker, options: .backwards) else { return nil }
        let assistant = String(actor[actor.index(actor.startIndex, offsetBy: 6)..<mark.lowerBound])
        let rest = actor[mark.upperBound...].split(separator: "/", omittingEmptySubsequences: false)
        guard !assistant.isEmpty, rest.count == 2, !rest[0].isEmpty else { return nil }
        let numbers = rest[1].components(separatedBy: "of")
        guard numbers.count == 2, let index = Int(numbers[0]), let total = Int(numbers[1]), total >= 1,
              (1...total).contains(index) else { return nil }
        return Parts(assistant: assistant, round: String(rest[0]), index: index, total: total)
    }

    /// 记忆按助手记：组队的执行者归到 `agent:<助手 id>`，别的原样。
    public static func memoryActor(_ actor: String) -> String { parse(actor).map { "agent:" + $0.assistant } ?? actor }
}

/// 组队的一个成员：一个编辑助手，加上这一版的思路（同一个助手出几版时各给一句）。
public struct TeamMember: Sendable, Equatable {
    public var assistant: AssistantDefinition
    public var angle: String?

    public init(assistant: AssistantDefinition, angle: String? = nil) {
        self.assistant = assistant
        self.angle = angle
    }
}

/// 一版的结果。
public struct TeamVersion: Sendable, Equatable {
    public enum State: Sendable, Equatable {
        /// 交成了待采用的建议。
        case proposed
        /// 交上去就采用了（跑的时候用户打开了自动采用）。
        case adopted
        /// 交了但采用不了（工程在这期间变了），草稿开着、标了过期。
        case conflicts([DraftConflict])
        /// 前面有一版交上去就采用了（或排队等自动采用）：这一版没交，草稿由它自己丢掉。
        case notSubmitted
        /// 跑完草稿里没有改动。
        case noChange
        /// 出错（模型、工具、提交）；起了草稿的由它自己丢掉。
        case failed(String)
        /// 可展示的草稿；候选不足或重复时不提交选版。
        case previewOnly
        case stale
        case cancelled
    }

    public var index: Int
    /// 助手 id 和显示名。
    public var assistant: String
    public var name: String
    public var actor: String
    /// 这一版起的草稿；没起草是 nil。
    public var draft: Int64?
    public var state: State
    /// 模型最后说的话。
    public var reply: String
    public var intent: String? = nil
    public var usage = TeamUsage()

    /// 草稿交给了用户（待采用、已采用、过期）：等用户定。
    public var awaitsUser: Bool {
        switch state {
        case .proposed, .adopted, .conflicts: return true
        case .notSubmitted, .noChange, .failed, .previewOnly, .stale, .cancelled: return false
        }
    }
}

public struct TeamUsage: Sendable, Equatable {
    public enum Stop: Sendable, Equatable { case budget, completed, failed, cancelled }
    public internal(set) var modelRequests = 0
    public internal(set) var toolCalls = 0
    public internal(set) var stop: Stop = .completed
}

public struct TeamResult: Sendable, Equatable {
    public var round: String
    public var versions: [TeamVersion]
    /// 交上去就采用了、或提交后发现开着自动采用的那一版：后面的没交。
    public var stoppedAt: Int?
    public var reviewRound: ReviewRound? = nil
    public var baselineSeq: Int64? = nil
}

public enum TeamError: Error, Equatable, CustomStringConvertible, LocalizedError {
    case versions(Int)
    case notEditor(String)
    case unsaved(String)
    case autoAdopt
    case comparisonUnavailable

    public var description: String {
        switch self {
        case .versions(let n): return "组队一次出 1 到 \(Team.maxVersions) 版，给了 \(n) 个成员"
        case .notEditor(let n): return "「\(n)」是评审助手，组队只用编辑助手"
        case .unsaved(let n): return "「\(n)」还没保存，确认保存后才能组队"
        case .autoAdopt: return "组队要先关掉自动采用：开着时每一版交上来就采用了，没法并排比"
        case .comparisonUnavailable: return "出三版需要固定作品的比较轮端点"
        }
    }

    public var errorDescription: String? { description }
}

public enum Team {
    /// 一轮最多几版：每多一版，模型花费多一份。
    public static let maxVersions = 3
    public static let maxRoundsPerVersion = 8
    public static let maxToolsPerRound = 4
    public static let maxClips = 32
    public static let maxTracks = 32
    public static let maxWindow = 120 * TimeBase.perSecond
    public static let maxToolResultBytes = 8192
    public static let intents = ["保留叙事", "精简节奏", "强化开头"]

    /// 显式出三版入口。调用方用当前作品的固定端点，并通过取消调用任务停止这一轮。
    public static func runThree(_ request: String, assistant: AssistantDefinition, selection: TeamSelection,
                                model: any ModelClient, tools: AgentTools, consent: any ConsentGate,
                                ledger: MemoryLedger? = nil,
                                log: @escaping @Sendable (String) -> Void = { _ in }) async throws -> TeamResult {
        guard let endpoint = tools.endpoint as? any ComparisonEndpoint else { throw TeamError.comparisonUnavailable }
        let runLease = try tools.leases.acquire("agent:team-comparison", name: "出三版")
        defer { runLease.release() }
        let projection = TeamProjection(endpoint, await endpoint.currentState(), selection, assistant)
        return try await run(request, members: intents.map { TeamMember(assistant: assistant, angle: $0) }, model: model,
                             tools: tools, consent: consent, rules: [:], ledger: ledger, log: log, comparison: projection)
    }

    /// 一句话交给每个成员各出一版（成员几个就几版，最多 3 版，并发跑，模型花费是单独跑的这么多倍），跑完按版本顺序
    /// 提交。`rules` 是各助手用户确认过的规则（按助手 id）；`ledger` 是这个作品的记忆账本，不给就不记组队的轮次。
    public static func run(_ request: String, members: [TeamMember], model: any ModelClient, tools: AgentTools,
                           consent: any ConsentGate, rules: [String: [String]] = [:], ledger: MemoryLedger? = nil,
                           log: @escaping @Sendable (String) -> Void = { _ in }) async throws -> TeamResult {
        try await run(request, members: members, model: model, tools: tools, consent: consent, rules: rules,
                      ledger: ledger, log: log, comparison: nil)
    }

    private static func run(_ request: String, members: [TeamMember], model: any ModelClient, tools: AgentTools,
                            consent: any ConsentGate, rules: [String: [String]], ledger: MemoryLedger?,
                            log: @escaping @Sendable (String) -> Void, comparison: TeamProjection?) async throws -> TeamResult {
        guard (1...maxVersions).contains(members.count) else { throw TeamError.versions(members.count) }
        for m in members {
            guard m.assistant.kind == .editor else { throw TeamError.notEditor(m.assistant.name) }
            guard !m.assistant.id.isEmpty else { throw TeamError.unsaved(m.assistant.name) }
        }
        if comparison == nil, await tools.endpoint.autoAdopt { throw TeamError.autoAdopt }
        let uuid = UUID().uuidString.lowercased()
        let round = comparison == nil ? String(uuid.prefix(8)) : uuid
        let total = members.count
        var leases: [ActorLease] = []
        defer { leases.forEach { $0.release() } }
        for (i, m) in members.enumerated() {
            let actor = TeamActor.make(assistant: m.assistant.id, round: round, index: i + 1, total: total)
            leases.append(try tools.leases.acquire(actor, name: "\(m.assistant.name)（第 \(i + 1) 版）"))
        }
        try await ledger?.teamStarted(round, total: total)
        let shared = RoundConsent(consent)
        let held = leases
        var versions = await withTaskGroup(of: TeamVersion.self) { group in
            for (i, m) in members.enumerated() {
                group.addTask {
                    await draft(request, i + 1, of: total, m, held[i], model: model, tools: tools, consent: shared,
                                rules: rules[m.assistant.id] ?? [], log: log, comparison: comparison)
                }
            }
            var out: [TeamVersion] = []
            for await v in group { out.append(v) }
            return out.sorted { $0.index < $1.index }
        }
        let reviewRound: ReviewRound?, stoppedAt: Int?
        if let comparison {
            reviewRound = await submitComparison(round, &versions, comparison, log: log)
            stoppedAt = nil
        } else {
            reviewRound = nil
            stoppedAt = await submit(&versions, tools.endpoint, log: log)
        }
        do {
            try await ledger?.teamFinished(round, live: versions.filter(\.awaitsUser).map(\.index))
        } catch {
            log("组队 \(round)：记忆账本没记上跑完（\(AgentTools.original(error))）")
        }
        return TeamResult(round: round, versions: versions, stoppedAt: stoppedAt, reviewRound: reviewRound,
                          baselineSeq: comparison?.base.seq)
    }

    /// 起草一版：和单独跑一样的循环，只是不给 propose，系统提示里说明这是第几版、思路是什么。
    static func draft(_ request: String, _ index: Int, of total: Int, _ m: TeamMember, _ lease: ActorLease,
                      model: any ModelClient, tools: AgentTools, consent: any ConsentGate, rules: [String],
                      log: @escaping @Sendable (String) -> Void, comparison: TeamProjection?) async -> TeamVersion {
        let d = m.assistant
        var config = AssistantConfig(definition: d, rules: rules)
        config.actor = lease.actor
        config.name = "\(d.name)（第 \(index) 版）"
        config.lease = lease
        config.tools = Set(d.tools).subtracting(["propose"])
        config.system = "你是「\(d.name)」。\(d.instructions)\n\n" + AssistantDefinition.rulesSection(rules)
            + teamRules(index, total, m.angle) + Assistant.defaultSystem
        if let comparison {
            config.comparison = comparison
            config.maxRounds = maxRoundsPerVersion
            config.scopes.formIntersection([.projectStructure])
            config.system = teamRules(index, total, m.angle)
                + "用 read_project 查看选区，再用片段别名修改草稿。时间单位是 flick。只剪短，不用波纹；移动仅在原轨。"
                + "分割时 newID 用未占用的 c1 至 c\(maxClips) 之一。"
                + "这一版最多 \(maxRoundsPerVersion) 次请求，每轮最多 \(maxToolsPerRound) 个工具调用。"
        }
        var v = TeamVersion(index: index, assistant: d.id, name: d.name, actor: lease.actor, draft: nil, state: .noChange,
                            reply: "", intent: m.angle)
        let assistant = Assistant(model: model, tools: tools, consent: consent, config: config,
                                  log: { log("第 \(index) 版：" + $0) })
        do {
            let reply = try await assistant.send(request)
            v.reply = reply.text
            // 只有正常说完的才交：来回次数到顶、回复被截断的是半截活，这一版没法接着跑（循环跑完就扔了）。
            switch reply.stopReason {
            case "end_turn": break
            case "refusal": v.state = .failed("模型拒绝了这个请求")
            case "max_rounds": v.state = .failed("来回次数到了上限，没改完")
            case "max_tools": v.state = .failed("单轮工具调用超过上限")
            case "max_tokens": v.state = .failed("回复被截断，没改完")
            default: v.state = .failed("没正常结束（\(reply.stopReason)）")
            }
            if ["max_rounds", "max_tools", "max_tokens"].contains(reply.stopReason) { v.usage.stop = .budget }
        } catch is CancellationError {
            v.state = .cancelled
        } catch is TeamProjection.Stale {
            v.state = .stale
            v.usage.stop = .failed
        } catch {
            v.state = .failed(AgentTools.describe(error))
        }
        let counts = await assistant.usage
        v.usage.modelRequests = counts.modelRequests
        v.usage.toolCalls = counts.toolCalls
        if case .failed = v.state, v.usage.stop != .budget { v.usage.stop = .failed }
        if v.state == .cancelled { v.usage.stop = .cancelled }
        v.draft = await tools.endpoint.openDraft(of: lease.actor)
        return v
    }

    /// 按版本顺序提交。回交上去就采用（或排队等自动采用）的那一版；它后面的不再交。
    static func submit(_ versions: inout [TeamVersion], _ endpoint: any CommandEndpoint,
                       log: @Sendable (String) -> Void) async -> Int? {
        var stoppedAt: Int?
        for i in versions.indices {
            guard let draft = versions[i].draft else { continue }
            let v = versions[i]
            if v.state == .cancelled || v.usage.stop == .failed || v.usage.stop == .budget {
                await discard(draft, v.actor, endpoint, log)
                continue
            }
            if stoppedAt != nil {
                versions[i].state = .notSubmitted
                await discard(draft, v.actor, endpoint, log)
                continue
            }
            do {
                switch try await endpoint.propose(actor: v.actor, title: title(v)).outcome {
                case .pending:
                    versions[i].state = .proposed
                    if await endpoint.autoAdopt { stoppedAt = v.index }  // 排着队等自动采用，或刚被打开
                case .adopted:
                    versions[i].state = .adopted
                    stoppedAt = v.index
                case .conflicts(_, let c):
                    versions[i].state = .conflicts(c)
                }
            } catch {
                versions[i].state = .failed(AgentTools.describe(error))
                await discard(draft, v.actor, endpoint, log)
            }
        }
        return stoppedAt
    }

    private static func submitComparison(_ round: String, _ versions: inout [TeamVersion], _ projection: TeamProjection,
                                         log: @Sendable (String) -> Void) async -> ReviewRound? {
        let endpoint = projection.endpoint, base = projection.base
        var candidates: [(draft: ReviewDraftReference, title: String)] = []
        var signatures: [([Placed?], Canvas?)] = []
        for i in versions.indices {
            let v = versions[i]
            guard let id = v.draft else { continue }
            if v.state == .stale {
                if Task.isCancelled { await discard(id, v.actor, endpoint, log) }
            } else if v.usage.stop != .completed {
                await discard(id, v.actor, endpoint, log)
            } else if let view = try? await endpoint.draft(id), let doc = view.document {
                let diff = projection.difference(doc, actor: v.actor)
                if diff == projection.difference(base.document, actor: v.actor), doc.canvas == base.document.canvas {
                    await discard(id, v.actor, endpoint, log)
                } else {
                    versions[i].state = .previewOnly
                    candidates.append((view.reviewReference, title(v)))
                    if !signatures.contains(where: { $0.0 == diff && $0.1 == doc.canvas }) {
                        signatures.append((diff, doc.canvas))
                    }
                }
            } else {
                versions[i].state = .failed("读不到这一版的草稿")
                versions[i].usage.stop = .failed
            }
        }
        let current = await endpoint.lastSeq
        if Task.isCancelled {
            for i in versions.indices {
                if versions[i].state == .previewOnly, let id = versions[i].draft {
                    await discard(id, versions[i].actor, endpoint, log)
                }
                versions[i].state = .cancelled
                versions[i].usage.stop = .cancelled
            }
        } else if current != base.seq {
            for i in versions.indices where versions[i].state == .previewOnly || versions[i].state == .noChange {
                versions[i].state = .stale
            }
        } else if signatures.count == maxVersions {
            do {
                let submitted = try await endpoint.submitForReview(roundID: round, baselineSeq: base.seq,
                                                                    candidates: candidates, policy: .compareThree)
                for i in versions.indices { versions[i].state = .proposed }
                return submitted
            } catch {
                let stale = await endpoint.lastSeq != base.seq
                for i in versions.indices {
                    versions[i].state = stale ? .stale : .failed(AgentTools.describe(error))
                    if !stale { versions[i].usage.stop = .failed }
                }
            }
        }
        return nil
    }

    /// 执行者自己丢自己的草稿：不是用户的取舍，记忆不算。
    static func discard(_ draft: Int64, _ actor: String, _ endpoint: any CommandEndpoint,
                        _ log: @Sendable (String) -> Void) async {
        do { try await endpoint.discardDraft(draft, actor: actor) } catch {
            log("草稿 \(draft) 没丢掉：\(AgentTools.original(error))")
        }
    }

    static func title(_ v: TeamVersion) -> String {
        let said = v.reply.split(whereSeparator: \.isNewline).first.map { "：" + $0.prefix(40) } ?? ""
        return "第 \(v.index) 版 · \(v.name)\(said)"
    }

    static func teamRules(_ index: Int, _ total: Int, _ angle: String?) -> String {
        """
        现在是组队出版本：同一句话一共出 \(total) 版，你做第 \(index) 版，各版互不相干，用户会并排比、挑一版采用。\
        \(angle.map { "这一版的思路：\($0)。" } ?? "")改动进你的草稿；改完就停，不要调 propose，应用会替你提交。\
        草稿到了 \(StoreOptions.draftMaxSteps) 步的上限也停在那里，说清还差什么，应用会把这一版交上去。

        """
    }
}

/// 一轮组队共用一次同意：同一范围只问用户一次（几版同时要就排队，前一个问完后一个直接用结果），拒绝过的这一轮
/// 不再问。还是同一个 ConsentGate，只是不重复问。
actor RoundConsent: ConsentGate {
    private let gate: any ConsentGate
    private var granted: Set<DataScope> = []
    private var denied: Set<DataScope> = []
    private var tail: Task<Void, Never>?

    init(_ gate: any ConsentGate) { self.gate = gate }

    func request(_ scopes: Set<DataScope>) async -> Set<DataScope> {
        let before = tail
        let turn = Task {
            await before?.value
            if !Task.isCancelled { await self.decide(scopes) }
        }
        tail = turn
        await withTaskCancellationHandler { await turn.value } onCancel: { turn.cancel() }
        return scopes.intersection(granted)
    }

    private func decide(_ scopes: Set<DataScope>) async {
        let ask = scopes.subtracting(granted).subtracting(denied)
        guard !ask.isEmpty else { return }
        let got = await gate.request(ask).intersection(ask)
        granted.formUnion(got)
        denied.formUnion(ask.subtracting(got))
    }
}
