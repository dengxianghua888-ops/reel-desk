// 记忆账本（S20 第一版）：每个作品一份，<作品目录>/agent/memory.json，按「执行者 × 规则」记用户怎么对待
// Agent 的建议。
//
//   {"format": "editing-agent/memory", "version": 1, "journalSeq": 读到的最后一条日志, "maxDraft": 见过的最大草稿 id,
//    "openDrafts": [还没定的 Agent 草稿 id…], "ignoredComments": ["<板 id>/<意见 id>"…], "counts": {"<执行者>": {"<规则>": {"adopted": …, "discarded": …,
//    "withdrawn": …, "ignored": …}}}}
//
// 信号从哪来：
// - 采用：日志里的 adopt_draft（params 里的 author、draft）。
// - 撤回：日志里反转一次采用的 undo 记一次，redo 抵消一次（params 的 command 是 adopt_draft）。undo 的 of 指向
//   那条 adopt_draft，redo 的 of 指向那条 undo，再 undo 指向那条 redo……顺着 of 往回找到 adopt_draft 取作者和草稿；
//   这次扫描里读过的直接取，之前的每往回一步读一条（同一步来回撤销、重做几次就几条）。
// - 丢弃：不进日志，按草稿 id 查。账本记着还没定的草稿 id 和见过的最大 id：每次只查这几个和之后新出现的（草稿 id
//   连续、不删），定了的移出。一个草稿一直不定，也只是每次多查它一个。只算别人丢的：`closedBy` 是草稿自己的执行者
//   （Agent 冲突后重来、评审板清上次试做的残留）不是用户的取舍，不算；clip-v5 之前关掉的老草稿不知道是谁丢的
//   （`closedBy` 为空），照旧算。
// - 忽略：不在日志里，评审板忽略、取消忽略时直接记（`setIgnored`）。按「板 id/意见 id」记着哪些算过，同一条
//   只算一次：评审记录和账本是两个文件，中间失败了重来不会重复计。
// - 组队（Assistants/Team.swift）：计数归到 `agent:<助手 id>`，不按轮各记一份。三版里挑一版，另外几版被用户丢掉
//   不算否决，记成「没被选上」。账本给还没定完的轮次记一小份（`teams`）：一共几版、哪几版有草稿在等用户、哪几版
//   用户定了、有没有一版被采用、之前先算成否决的有几条。一轮里先丢后采的，采用时把那几条改记成「没被选上」。
//   一版只由用户定（采用，或别人丢）：执行者自己丢的草稿不算定——可能是它丢了重来，也可能是 Team 收尾丢掉没交的，
//   后一种跑完时就不在等用户了。Team 开跑前报一共几版（`teamStarted`），跑完报哪几版的草稿交给了用户
//   （`teamFinished`）；跑着的时候没定的都算没定，跑完了不在等用户的算定了。每一版都定了才删这一轮，账本不随历史
//   涨。跑到一半应用退了（Team 没报跑完）：这个进程第一次读账本时，上个进程留下的「还在跑」一律当跑完了——组队
//   跑不过进程；扫描时看到还开着、待采用的草稿照样算在等用户。Team 没给账本（`teamStarted` 没报过）的轮次照单独的算。
// 规则：评审试做的草稿，按草稿 id 的指针只读那一块评审板查（`ReviewStore.rule(ofDraft:)`）；角色助手的、查不到的
// （评审记录没写下来就崩了），都记在「整体」（空字符串）下。不从草稿标题里解析：标题是给人看的。
//
// 成本：一次扫描只读上次之后的日志、还没定的草稿和新草稿，不随历史涨（不变量第 1 条）。要用数的时候（算候选、
// 显示采用比例前）在后台调 `refresh`；跟着草稿事件（`follow`）时，提交、采用、丢弃之后也扫一遍，文件里的计数
// 当场跟上（撤回不是草稿事件，下次扫描才算上）。不在每条命令后跑，不靠定时器。游标和计数在同一次写入里：中途崩了，下次从旧
// 游标重扫，不会重复计。一个作品目录一个账本对象（`at`），扫描和记忽略都在它上面排队，一个做完下一个才开始。
import Foundation
import Kernel

public actor MemoryLedger {
    public static let format = "editing-agent/memory"
    public static let version = 1
    /// 一次读几条日志。
    static let pageSize = 500

    public nonisolated let workDirectory: String
    public nonisolated let path: String
    private var loaded: State?
    private var running = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    /// 这个作品目录的账本；同一个目录总是同一个对象（扫描和记忽略在它上面排队）。
    public static func at(_ workDirectory: String) -> MemoryLedger { registry.ledger(workDirectory) }

    private init(workDirectory: String) {
        self.workDirectory = workDirectory
        path = Self.path(workDirectory)
    }

    static func path(_ workDirectory: String) -> String { workDirectory + "/agent/memory.json" }

    /// 跟着这个作品的草稿事件扫。扫不成（写盘失败）这次就算了：下次要用数时 `refresh` 照常再扫，会报出来。
    public nonisolated func follow(_ watch: DraftWatch, endpoint: any CommandEndpoint) -> DraftWatch.Listening {
        watch.listen { [weak self] _ in _ = try? await self?.refresh(endpoint) }
    }

    /// 只读文件里的计数，不扫描（把各作品加起来时用；没扫过的作品是上次扫到的数）。
    public static func counts(workDirectory: String) throws -> MemoryCounts {
        try read(path(workDirectory)).counts
    }

    /// 读上次之后新的日志和草稿，把计数记下来，回现在的计数。
    public func refresh(_ endpoint: any CommandEndpoint) async throws -> MemoryCounts {
        try await exclusive {
            try await scan(endpoint)
            return try state().counts
        }
    }

    /// 组队开跑：这一轮一共几版。
    public func teamStarted(_ round: String, total: Int) async throws {
        try await exclusive {
            var s = try state()
            s.teams = (s.teams ?? [:]).merging([round: TeamRound(total: total)]) { a, _ in a }
            try save(s)
        }
    }

    /// 组队跑完：`live` 是草稿交给了用户的版本号（待采用、已采用、过期），其余的不会再等用户了。
    public func teamFinished(_ round: String, live: [Int]) async throws {
        try await exclusive {
            var s = try state()
            guard var r = s.teams?[round] else { return }
            r.running = false
            r.live = Array(Set(r.live).union(live)).sorted()
            s.teams?[round] = r.done ? nil : r
            if s.teams?.isEmpty == true { s.teams = nil }
            try save(s)
        }
    }

    /// 评审板忽略（`on`）或取消忽略一条意见（`comment` 是「板 id/意见 id」）。已经是这个状态就什么都不做。
    func setIgnored(_ comment: String, _ on: Bool, actor: String, rule: String) async throws {
        try await exclusive {
            var s = try state()
            guard s.ignoredComments.contains(comment) != on else { return }
            if on { s.ignoredComments.append(comment) } else { s.ignoredComments.removeAll { $0 == comment } }
            s.counts.add(actor, rule, \.ignored, on ? 1 : -1)
            try save(s)
        }
    }

    /// 排队：前一个做完（中间有 await 也算没完）下一个才开始；做完直接交给排在最前的。
    private func exclusive<T>(_ body: () async throws -> T) async throws -> T {
        if running { await withCheckedContinuation { waiting.append($0) } } else { running = true }
        defer { if waiting.isEmpty { running = false } else { waiting.removeFirst().resume() } }
        return try await body()
    }

    // MARK: 扫描

    private func scan(_ endpoint: any CommandEndpoint) async throws {
        let start = try state()
        var delta = MemoryCounts()
        var rules = RuleIndex(store: ReviewStore(workDirectory: workDirectory))
        // 日志：只读游标之后的。
        var seq = start.journalSeq
        var seen: [Int64: JournalEntry] = [:]  // 这次读到的采用、撤销、重做，往回找时不再读
        var teams = start.teams ?? [:]
        // 组队的一版被采用：这一轮标上（只标一次），之前先算成否决的改记成「没被选上」。
        func adopted(_ t: TeamActor.Parts) {
            guard var r = teams[t.round] else { return }
            r.settle(t.index)
            if !r.adopted {
                r.adopted = true
                for (actor, n) in r.rejected {
                    delta.add(actor, "", \.discarded, -n)
                    delta.add(actor, "", \.notChosen, n)
                }
                r.rejected = [:]
            }
            teams[t.round] = r
        }
        while true {
            let page = try await endpoint.entries(after: seq, limit: Self.pageSize)
            for e in page {
                seq = e.seq
                guard ["adopt_draft", "undo", "redo"].contains(e.name) else { continue }
                seen[e.seq] = e
                if e.name == "adopt_draft", let a = Self.adoption(e.params) {
                    delta.add(TeamActor.memoryActor(a.author), try rules.rule(a.draft, a.author), \.adopted, 1)
                    if let t = TeamActor.parse(a.author) { adopted(t) }
                } else if e.name != "adopt_draft", let a = try await Self.reversedAdoption(e, endpoint, seen) {
                    delta.add(TeamActor.memoryActor(a.author), try rules.rule(a.draft, a.author), \.withdrawn,
                              e.name == "undo" ? 1 : -1)
                }
            }
            if page.count < Self.pageSize { break }
        }
        // 草稿：还没定的，加上见过的最大 id 之后新出现的。采用的已经在日志里算过，这里只记丢弃。
        var open = Set(start.openDrafts)
        var maxDraft = start.maxDraft
        func settle(_ view: DraftView) throws {
            let team = TeamActor.parse(view.actor).flatMap { t in teams[t.round].map { _ in t } }
            switch view.status {
            case .open, .pending:
                open.insert(view.id)
                if let t = team { teams[t.round]?.live.insertSorted(t.index) }
            case .discarded:
                open.remove(view.id)
                if let t = team { teams[t.round]?.live.removeAll { $0 == t.index } }
                // 自己丢的不算，也不算这一版定了：它可能丢了重来（草稿 id 按先后扫，重来的那份在后面，又会记成在等用户）。
                guard view.closedBy != view.actor else { return }
                if let t = team { teams[t.round]?.settle(t.index) }
                let actor = TeamActor.memoryActor(view.actor), rule = try rules.rule(view.id, view.actor)
                if let t = team, teams[t.round]?.adopted == true {
                    delta.add(actor, rule, \.notChosen, 1)
                } else {
                    delta.add(actor, rule, \.discarded, 1)
                    if let t = team { teams[t.round]?.rejected[actor, default: 0] += 1 }
                }
            case .adopted:
                open.remove(view.id)
                if let t = team { adopted(t) }  // 采用的那条日志可能下次扫描才读到：这一轮先标上
            }
        }
        for id in start.openDrafts.sorted() {
            if let view = try await endpoint.draft(id) { try settle(view) } else { open.remove(id) }
        }
        while let view = try await endpoint.draft(maxDraft + 1) {
            maxDraft += 1
            if view.actor.hasPrefix("agent:") { try settle(view) }
        }
        // 写回：游标、还没定的草稿和这次的计数，一次写。
        var now = start
        now.journalSeq = seq
        now.maxDraft = maxDraft
        now.openDrafts = open.sorted()
        teams = teams.filter { !$0.value.done }
        now.teams = teams.isEmpty ? nil : teams
        now.counts.merge(delta)
        try save(now)
    }

    /// adopt_draft 的作者和草稿；作者不是 agent: 开头的不算。
    static func adoption(_ params: String) -> (author: String, draft: Int64)? {
        guard let p = try? JSONValue.parse(params), let author = p["author"]?.stringValue, author.hasPrefix("agent:"),
              let draft = p["draft"]?.intValue else { return nil }
        return (author, draft)
    }

    /// 这条撤销、重做反转的是一次采用：顺着 of 往回找到那条 adopt_draft，回它的作者和草稿。
    static func reversedAdoption(_ e: JournalEntry, _ endpoint: any CommandEndpoint, _ seen: [Int64: JournalEntry])
        async throws -> (author: String, draft: Int64)? {
        var at = e
        while at.name == "undo" || at.name == "redo" {
            guard let p = try? JSONValue.parse(at.params), let of = p["of"]?.intValue, of < at.seq else { return nil }
            if let command = p["command"]?.stringValue, command != "adopt_draft" { return nil }
            if let hit = seen[of] { at = hit; continue }
            guard let target = try await endpoint.entries(after: of - 1, limit: 1).first, target.seq == of else { return nil }
            at = target
        }
        return at.name == "adopt_draft" ? adoption(at.params) : nil
    }

    // MARK: 文件

    struct State: Codable {
        var format = MemoryLedger.format
        var version = MemoryLedger.version
        var journalSeq: Int64 = 0
        var maxDraft: Int64 = 0
        var openDrafts: [Int64] = []
        var ignoredComments: [String] = []
        var counts = MemoryCounts()
        /// 还没定完的组队轮次；没有就不写。
        var teams: [String: TeamRound]?
    }

    /// 一轮组队的小账。
    struct TeamRound: Codable, Equatable {
        var total: Int
        /// Team 还在跑：哪一版都可能还会起草、重来。
        var running = true
        /// 有草稿在等用户的版本（开着、待采用）。
        var live: [Int] = []
        /// 用户定了的版本（采用，或别人丢掉）。
        var settled: [Int] = []
        var adopted = false
        /// 先算成了否决的丢弃：执行者 → 条数。这一轮有一版被采用时改记成「没被选上」。
        var rejected: [String: Int] = [:]

        init(total: Int) { self.total = total }

        /// 每一版都定了：用户定了，或者跑完了、不在等用户。
        var done: Bool { (1...max(total, 1)).allSatisfy { settled.contains($0) || (!running && !live.contains($0)) } }

        mutating func settle(_ index: Int) { settled.insertSorted(index) }
    }

    private func state() throws -> State {
        if let loaded { return loaded }
        var s = try Self.read(path)
        // 这个进程第一次读：上个进程留下的「还在跑」都跑不完了（组队跑不过进程），当跑完了；下次扫描时删定完的。
        for round in s.teams?.keys.sorted() ?? [] { s.teams?[round]?.running = false }
        loaded = s
        return s
    }

    private func save(_ s: State) throws {
        try Self.wrap { try AtomicFile.write(try AtomicFile.encode(s), to: path) }
        loaded = s
    }

    static func read(_ path: String) throws -> State {
        try wrap {
            guard let (_, data) = try AtomicFile.read(path, format: format, maxVersion: version) else { return State() }
            return try AtomicFile.decode(State.self, data)
        }
    }

    private static func wrap<T>(_ body: () throws -> T) throws -> T {
        do { return try body() } catch let e as StoredFileError { throw MemoryError(e) }
    }

    private static let registry = Registry()

    private final class Registry: @unchecked Sendable {
        private let lock = NSLock()
        private var ledgers: [String: MemoryLedger] = [:]

        func ledger(_ dir: String) -> MemoryLedger {
            let key = (dir as NSString).standardizingPath
            return lock.withLock {
                if let l = ledgers[key] { return l }
                let l = MemoryLedger(workDirectory: key)
                ledgers[key] = l
                return l
            }
        }
    }
}

extension Array where Element == Int {
    mutating func insertSorted(_ n: Int) {
        guard !contains(n) else { return }
        append(n)
        sort()
    }
}

/// 按草稿 id 查评审规则，一次扫描里同一个草稿只查一次（采用、撤销、重做可能在同一次扫描里）。
struct RuleIndex {
    let store: ReviewStore
    private var found: [Int64: String] = [:]

    init(store: ReviewStore) { self.store = store }

    /// 评审执行者的草稿查规则；角色助手的、查不到的是「整体」（空字符串）。
    mutating func rule(_ draft: Int64, _ actor: String) throws -> String {
        guard AssistantDefinition.id(ofActor: actor)?.review == true else { return "" }
        if let hit = found[draft] { return hit }
        let rule = try store.rule(ofDraft: draft) ?? ""
        found[draft] = rule
        return rule
    }
}

public enum MemoryError: Error, Equatable, CustomStringConvertible, LocalizedError {
    case newerFormat(Int)
    case unreadable(String)
    case io(String)

    init(_ e: StoredFileError) {
        switch e {
        case .newer(let v): self = .newerFormat(v)
        case .unreadable(let m): self = .unreadable(m)
        case .io(let m): self = .io(m)
        }
    }

    public var description: String {
        switch self {
        case .newerFormat(let v): return "记忆文件是新版本（第 \(v) 版）写的，这个版本读不了，也不会覆盖它"
        case .unreadable(let m): return "记忆文件读不懂：\(m)"
        case .io(let m): return "记忆文件读写失败：\(m)"
        }
    }

    public var errorDescription: String? { description }
}
