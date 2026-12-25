// 记忆的计数、采用比例和候选偏好（S20 第一版）。
//
// - 计数（`Tally`）：按「执行者 × 规则」记采用、丢弃、撤回、忽略、没被选上。规则是评审意见的 rule；角色助手的、
//   查不到的记在「整体」（空字符串）下。组队的执行者归到 `agent:<助手 id>`（`TeamActor.memoryActor`）。
// - 没被选上：组队时同一轮有一版被采用，其余被用户丢掉（界面替用户丢兄弟版）。三版里挑一版不等于否了另外两版，
//   不进采用比例。
// - 采用比例 = 采用了又没撤回的 ÷ 用户做过决定的（采用 + 丢弃 + 忽略；撤回是采用之后的事，不重复算进分母）。
//   按「助手 × 规则」和按助手（各规则加起来）两级给界面当基线。
// - 候选：把各作品的账本加起来（`Memory.totals`），样本够数、采用比例很低或很高的，提一条候选。候选只是算出来的：
//   不存，也不影响任何助手；用户确认（`AssistantLibrary.confirmRule`）才成为规则，接在那个助手的角色说明后面；
//   拒绝（`declineRule`）的以后不再提。
// - 加起来的成本随作品数涨：只在用户打开偏好面板、或主动要候选时算，不放在启动、发消息这类常走的路上。当前作品先
//   `MemoryLedger.refresh` 一下（增量，便宜）；别的作品用它们上次扫到的数。
import Foundation
import Kernel

/// 候选的阈值。来源：A-6 方案里定的初值（主推 2026-12-10）。以后调只改这一处。
public enum MemoryThresholds {
    /// 至少这么多次决定（采用 + 丢弃 + 忽略）才提候选。
    public static let minSamples = 5
    /// 采用比例不超过它：提「少做这类」。
    public static let lowRatio = 0.2
    /// 采用比例不低于它：提「多做这类」。
    public static let highRatio = 0.8
}

public struct Tally: Codable, Sendable, Equatable {
    public var adopted = 0
    public var discarded = 0
    public var withdrawn = 0
    public var ignored = 0
    public var notChosen = 0

    public init(adopted: Int = 0, discarded: Int = 0, withdrawn: Int = 0, ignored: Int = 0, notChosen: Int = 0) {
        self.adopted = adopted
        self.discarded = discarded
        self.withdrawn = withdrawn
        self.ignored = ignored
        self.notChosen = notChosen
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        adopted = try c.decodeIfPresent(Int.self, forKey: .adopted) ?? 0
        discarded = try c.decodeIfPresent(Int.self, forKey: .discarded) ?? 0
        withdrawn = try c.decodeIfPresent(Int.self, forKey: .withdrawn) ?? 0
        ignored = try c.decodeIfPresent(Int.self, forKey: .ignored) ?? 0
        notChosen = try c.decodeIfPresent(Int.self, forKey: .notChosen) ?? 0
    }

    /// 用户做过决定的次数。
    public var samples: Int { adopted + discarded + ignored }
    /// 采用了又没撤回的 ÷ 做过决定的；没有样本是 nil。
    public var ratio: Double? { samples == 0 ? nil : Double(max(adopted - withdrawn, 0)) / Double(samples) }

    static func + (a: Tally, b: Tally) -> Tally {
        Tally(adopted: a.adopted + b.adopted, discarded: a.discarded + b.discarded, withdrawn: a.withdrawn + b.withdrawn,
              ignored: a.ignored + b.ignored, notChosen: a.notChosen + b.notChosen)
    }
}

/// 执行者 → 规则 → 计数。文件里就是这个字典。
public struct MemoryCounts: Codable, Sendable, Equatable {
    public private(set) var byActor: [String: [String: Tally]] = [:]

    public init() {}

    public subscript(actor: String, rule: String) -> Tally { byActor[actor]?[rule] ?? Tally() }

    /// 按执行者，各规则加起来。
    public func total(_ actor: String) -> Tally { (byActor[actor] ?? [:]).values.reduce(Tally(), +) }

    mutating func add(_ actor: String, _ rule: String, _ field: WritableKeyPath<Tally, Int>, _ n: Int) {
        byActor[actor, default: [:]][rule, default: Tally()][keyPath: field] += n
    }

    mutating func merge(_ other: MemoryCounts) {
        for (actor, rules) in other.byActor {
            for (rule, t) in rules { byActor[actor, default: [:]][rule] = self[actor, rule] + t }
        }
    }

    public init(from decoder: Decoder) throws { byActor = try decoder.singleValueContainer().decode([String: [String: Tally]].self) }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(byActor)
    }
}

/// 一条候选偏好：确认后 `text` 成为这个助手的规则。
public struct Candidate: Sendable, Equatable {
    public enum Kind: String, Sendable {
        case fewer, more
    }

    /// 助手 id。
    public var assistant: String
    public var actor: String
    /// 评审规则；空字符串是整体。
    public var rule: String
    public var kind: Kind
    public var tally: Tally
    public var text: String

    /// 拒绝后记下的键。
    public var key: String { "\(actor)|\(rule)|\(kind.rawValue)" }
}

public enum Memory {
    /// 各作品账本里的计数加起来；只读文件，不扫描。
    public static func totals(workDirectories: [String]) throws -> MemoryCounts {
        var sum = MemoryCounts()
        for dir in workDirectories { sum.merge(try MemoryLedger.counts(workDirectory: dir)) }
        return sum
    }

    /// 作品库里所有作品的账本加起来。
    public static func totals(library: Library) throws -> MemoryCounts {
        try totals(workDirectories: library.list().map { library.projectDirectory($0.id) })
    }

    /// 候选偏好：样本够数、采用比例很低或很高的「助手 × 规则」。助手库里没有的执行者（agent:assistant、外接
    /// Agent）、拒绝过的、已经是规则的不提。
    public static func candidates(_ totals: MemoryCounts, assistants: AssistantLibrary) throws -> [Candidate] {
        var out: [Candidate] = []
        for actor in totals.byActor.keys.sorted() {
            guard let (id, review) = AssistantDefinition.id(ofActor: actor), try assistants.find(id) != nil else { continue }
            let memory = try assistants.memory(of: id)
            for (rule, t) in totals.byActor[actor]!.sorted(by: { $0.key < $1.key }) {
                guard t.samples >= MemoryThresholds.minSamples, let ratio = t.ratio else { continue }
                let kind: Candidate.Kind
                if ratio <= MemoryThresholds.lowRatio { kind = .fewer } else if ratio >= MemoryThresholds.highRatio {
                    kind = .more
                } else { continue }
                let c = Candidate(assistant: id, actor: actor, rule: rule, kind: kind, tally: t,
                                  text: text(kind, rule: rule, review: review))
                if !memory.declined.contains(c.key), !memory.rules.contains(c.text) { out.append(c) }
            }
        }
        return out
    }

    static func text(_ kind: Candidate.Kind, rule: String, review: Bool) -> String {
        switch (kind, rule.isEmpty) {
        case (.fewer, false): return "「\(rule)」这类问题，用户多半不采用：少报，只报把握高的。"
        case (.more, false): return "「\(rule)」这类问题，用户多半采用：优先看、优先报。"
        case (.fewer, true):
            return review ? "用户多半不采用你的评审意见：只报把握高的，少而准。"
                : "用户多半不采用你的改动：动手前先说清要改什么，一次改小一点。"
        case (.more, true): return review ? "用户多半采用你的评审意见：照现在的标准继续。" : "用户多半采用你的改动：照现在的做法继续。"
        }
    }
}
