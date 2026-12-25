// 编辑会话的数据类型、内核自用的两条命令，和采用时的冲突判定（STATE 第 21 条；流程见 Drafts.swift）。
//
// - `adopt_draft`：采用一条建议。参数带草稿的全部步骤（命令名和参数），套用时在当前文档上按顺序重跑，
//   差异是各步差异按顺序的一组（`Diff.group`），所以整组占撤销栈一格，撤销一步整组回去。重放时
//   `.diff` 逐个套，`.command` 重跑各步再逐字段比对。
// - `set_auto_adopt`：工程级设置「自动采用」。不能撤销，差异为空；当前值在 meta 里，和这条日志同一个
//   事务写。
//
// 两条都登记在每个登记表里（能解码、能重放），但不在 `infos` 里，也不能按名字从外面提交：Agent 的工具
// 清单里没有它们，只能经 `Engine` 的草稿接口和设置接口走。
import Foundation

public enum DraftStatus: String, Codable, Sendable {
    /// 还在起草，可以继续加步。
    case open
    /// 已提交，等用户采用。
    case pending
    case adopted
    case discarded
}

/// 草稿里的一步。
public struct DraftStep: Equatable, Sendable {
    public let name: String
    /// 参数，规范 JSON。
    public let params: String
    /// 这一步在草稿上的差异，规范 JSON。
    public let diff: String
}

/// 采用不了的一处原因。
public struct DraftConflict: Codable, Equatable, Sendable {
    /// 草稿第几步（从 1 数）。
    public let step: Int
    public let command: String
    /// 碰到的片段或素材 id；不是某个 id 时为空串。
    public let target: String
    /// 别人那一步的日志序号和执行者；重跑报错或对不上时为 0 和空串。
    public let seq: Int64
    public let actor: String
    public let reason: String
}

public struct DraftView: Sendable {
    public let id: Int64
    public let actor: String
    public let baseline: Int64
    public let status: DraftStatus
    public let title: String
    /// 采用那条日志的序号；没采用为 0。
    public let adoptedSeq: Int64
    /// 采用、丢弃之后为空（采用的那条日志里有全部步骤）。
    public let steps: [DraftStep]
    /// 非空表示过期：采用不了，要先 rebase（多半还会冲突）或丢弃。
    public let conflicts: [DraftConflict]
    /// 草稿此刻的文档；采用、丢弃之后，或打开工程时恢复不了，为 nil。
    public let document: Document?
    /// 采用或丢弃它的执行者（用户、`auto:…`、Agent 自己）；还开着、待审，或 clip-v5 之前关掉的（不知道是谁）为 nil。
    public let closedBy: String?
    /// 哪个作品的草稿：工程库路径的摘要（草稿 id 只在一个作品里不重），`basis` 里带着它。
    public let work: String
}

/// 改了一次草稿的回执：返回时已落盘。
public struct DraftReceipt: Equatable, Sendable {
    public let draft: Int64
    /// 草稿现在有几步。
    public let steps: Int
    public let baseline: Int64
    /// 这一次对草稿文档的差异，规范 JSON。
    public let diff: String
    /// 带请求键重发、上次已经做过（Requests.swift）：这是上次那一步的回执，这次没再执行。
    public let duplicate: Bool
    /// 草稿现在的状态。新做的一步总是 open；重发时草稿可能后来被提交、采用或丢了。
    public let draftStatus: DraftStatus
    /// 组合工具的附加回执，内核只保存原文。
    public let extra: String?
}

/// 提交草稿的回执。
public struct ProposeReceipt: Equatable, Sendable {
    public let outcome: DraftOutcome
    /// 带请求键重发、上次已经提交过（Requests.swift）：`outcome` 是上次的结果，这次没再执行。
    public let duplicate: Bool
    /// 草稿现在的状态（重发时可能已经被采用或丢了）。
    public let draftStatus: DraftStatus
}

public enum DraftOutcome: Equatable, Sendable {
    /// 成了待审的建议。
    case pending(draft: Int64)
    /// 已并进工程，回执是那条 `adopt_draft` 日志。
    case adopted(draft: Int64, receipt: Receipt)
    /// 采用不了，草稿已标过期。
    case conflicts(draft: Int64, [DraftConflict])
}

/// 内存里的一份草稿（打开的和待审的）。
struct Draft {
    struct Step {
        let command: any EditCommand
        let name: String
        let params: String
        let diff: Diff
        let diffText: String
    }

    let id: Int64
    let actor: String
    var baseline: Int64
    var status: DraftStatus
    var title: String
    var steps: [Step] = []
    var conflicts: [DraftConflict] = []
    var document: Document?
    /// 草稿里撤销掉、还能重做的步，只在内存里。
    var undone: [Step] = []
    /// 打开工程时步骤读不出来（比如新版本不认识了）：只能丢弃。
    var unreadable = false

    func view(work: String) -> DraftView {
        DraftView(id: id, actor: actor, baseline: baseline, status: status, title: title, adoptedSeq: 0,
                  steps: steps.map { DraftStep(name: $0.name, params: $0.params, diff: $0.diffText) },
                  conflicts: conflicts, document: document, closedBy: nil, work: work)
    }
}

struct AdoptDraft: EditCommand {
    static let name = "adopt_draft"
    static let action = "采用建议"
    static let summary = "采用一条建议：在当前工程上按顺序重跑草稿里的各步，整组算一步"
    static var paramsSchema: String {
        Schema.text(Schema.object([
            "draft": Schema.integer("草稿 id", minimum: 1),
            "author": Schema.string("起草的执行者"),
            "baseline": Schema.integer("草稿分出时日志到了第几条", minimum: 0),
            "title": Schema.string("建议的标题", minLength: 0),
            "steps": ["type": "array", "description": "各步的命令名和参数",
                      "items": Schema.object(["name": Schema.string("命令名"), "params": ["type": "object"]])],
        ]))
    }

    var draft: Int64
    var author: String
    var baseline: Int64
    var title: String
    var steps: [any EditCommand]

    init(draft: Int64, author: String, baseline: Int64, title: String, steps: [any EditCommand]) {
        self.draft = draft
        self.author = author
        self.baseline = baseline
        self.title = title
        self.steps = steps
    }

    /// 在工程上就地重跑各步（不复制文档）。每步不合法时文档不变；后面一步不合法，前面做过的按反向
    /// 倒着撤回，整组和没做一样。
    func apply(to doc: inout Document) throws -> Diff {
        var diffs: [Diff] = []
        do {
            for step in steps { diffs.append(try step.apply(to: &doc)) }
        } catch {
            for d in diffs.reversed() { try? d.inverted().apply(to: &doc) }
            throw error
        }
        return Diff(group: diffs)
    }

    private enum CodingKeys: String, CodingKey { case draft, author, baseline, title, steps }
    private enum StepKeys: String, CodingKey { case name, params }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        draft = try c.decode(Int64.self, forKey: .draft)
        author = try c.decode(String.self, forKey: .author)
        baseline = try c.decode(Int64.self, forKey: .baseline)
        title = try c.decode(String.self, forKey: .title)
        guard let registry = decoder.userInfo[CommandRegistry.userInfoKey] as? CommandRegistry else {
            throw KernelError.invalid("解采用建议的各步要用登记表")
        }
        var list = try c.nestedUnkeyedContainer(forKey: .steps)
        var steps: [any EditCommand] = []
        while !list.isAtEnd {
            let s = try list.nestedContainer(keyedBy: StepKeys.self)
            steps.append(try registry.decodeStep(name: try s.decode(String.self, forKey: .name),
                                                 from: try s.superDecoder(forKey: .params)))
        }
        self.steps = steps
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(draft, forKey: .draft)
        try c.encode(author, forKey: .author)
        try c.encode(baseline, forKey: .baseline)
        try c.encode(title, forKey: .title)
        var list = c.nestedUnkeyedContainer(forKey: .steps)
        for step in steps {
            var s = list.nestedContainer(keyedBy: StepKeys.self)
            try s.encode(type(of: step).name, forKey: .name)
            try step.encode(to: s.superEncoder(forKey: .params))
        }
    }
}

struct SetAutoAdopt: EditCommand {
    static let name = "set_auto_adopt"
    static let action = "设置自动采用"
    static let summary = "工程级设置：Agent 提交建议后立刻采用（默认关），只有用户能改"
    static var paramsSchema: String { Schema.text(Schema.object(["on": Schema.boolean("开还是关")])) }
    static var undoable: Bool { false }

    var on: Bool

    func apply(to doc: inout Document) throws -> Diff { Diff() }
}

// MARK: - 冲突判定

/// 一段差异碰过什么。
struct Footprint {
    var clips: Set<String> = []
    var assets: Set<String> = []
    /// 碰到的时间线位置里最靠后的（片段的结束、平移的起点）；-1 表示没碰位置。
    var reach: Ticks = -1
    /// 平移（by 不为 0）的起点。
    var shifts: [Ticks] = []

    init(_ diff: Diff) { add(diff) }

    private mutating func add(_ d: Diff) {
        d.group.forEach { add($0) }
        for a in d.addedAssets + d.removedAssets { assets.insert(a.id) }
        for p in d.removed + d.added {
            clips.insert(p.clip.id)
            reach = max(reach, p.clip.end)
        }
        for s in d.shifts where s.by != 0 {
            shifts.append(s.from)
            reach = max(reach, s.from + 1)
        }
    }
}

enum DraftCheck {
    /// 补充 A：在 `doc` 上按顺序重跑各步。任何一步报错，或差异和草稿里存的不一样，就是冲突——命令参数都是
    /// 绝对位置和 id，差异一样就说明效果和用户预览的一样。有冲突时 `doc` 停在出错那一步之前。
    static func rerun(_ steps: [Draft.Step], on doc: inout Document) -> DraftConflict? {
        for (i, s) in steps.enumerated() {
            do {
                guard try s.command.apply(to: &doc) == s.diff else {
                    return DraftConflict(step: i + 1, command: s.name, target: "", seq: 0, actor: "",
                                         reason: "在当前工程上重跑，改动和草稿里的不一样：它碰的地方在基线之后被改过")
                }
            } catch {
                return DraftConflict(step: i + 1, command: s.name, target: "", seq: 0, actor: "",
                                     reason: "在当前工程上重跑失败：\(error)")
            }
        }
        return nil
    }

    /// 补充 C：草稿改过的片段用到的素材，在基线之后被换了文件（relink_asset）。重跑的差异一样，剪的却已经不是
    /// 用户预览时那个文件。拿草稿文档里的登记（基线时的身份）和当前工程比，不翻日志，基线落后多远都一样。草稿
    /// 自己登记、去掉、换过文件的素材不在这里比，由重跑核对。最多报一处。
    static func relinked(_ steps: [Draft.Step], draft: Document, current: Document) -> DraftConflict? {
        let own = Set(steps.flatMap(\.diff.registeredIDs))
        for (i, s) in steps.enumerated() {
            for id in s.diff.clipAssets.sorted() where !own.contains(id) && draft.assets[id] != current.assets[id] {
                return DraftConflict(step: i + 1, command: s.name, target: id, seq: 0, actor: "",
                                     reason: "素材 \(id) 在基线之后换了文件，这一步剪的是换之前的那个")
            }
        }
        return nil
    }

    /// a、b 两条：基线之后别人的某一步碰了草稿碰过的片段或素材，或者在草稿碰到的位置之前平移了时间线
    /// （不分轨道：文字常常对着别的轨道上的画面）。别人的每一步最多报一处。
    static func overlap(_ steps: [Draft.Step], others: [JournalEntry], limit: Int) throws -> [DraftConflict] {
        let mine = steps.map { Footprint($0.diff) }
        var out: [DraftConflict] = []
        for e in others where out.count < limit {
            let theirs = Footprint(try JSONDecoder().decode(Diff.self, from: Data(e.diff.utf8)))
            for (i, m) in mine.enumerated() {
                let what: (target: String, reason: String)
                if let id = m.clips.intersection(theirs.clips).sorted().first {
                    what = (id, "片段 \(id) 在第 \(e.seq) 步被 \(e.actor) 改过（\(e.name)）")
                } else if let id = m.assets.intersection(theirs.assets).sorted().first {
                    what = (id, "素材 \(id) 在第 \(e.seq) 步被 \(e.actor) 改过（\(e.name)）")
                } else if let f = theirs.shifts.filter({ $0 < m.reach }).min() {
                    what = ("", "第 \(e.seq) 步 \(e.actor) 从 \(TimeBase.seconds(f)) 起平移了时间线（\(e.name)），这一步的位置在它后面")
                } else {
                    continue
                }
                out.append(DraftConflict(step: i + 1, command: steps[i].name, target: what.target, seq: e.seq,
                                         actor: e.actor, reason: what.reason))
                break
            }
        }
        return out
    }
}
