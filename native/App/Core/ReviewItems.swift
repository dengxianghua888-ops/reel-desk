// 审阅条要显示的东西（U-4a，纯函数，快测覆盖）。
//
// - 同一时间只审一份：待审（pending）的建议里最早的那份；其余的只报还有几份排着。还在起草（open）的不上条。
// - 「改了什么」一步一行：动作是命令登记表里的中文名；对象和位置从这一步的差异里读（拿走、放上的片段），
//   不解参数、不自己重算。位置换算到你现在的作品上（见 `changes`）。清单是打开时才算的，不随每次刷新算。
// - 过期（内核核对基线发现被你改过）的处数从冲突里数，几条冲突落在同一步算一处。
// - 组队出的几版（执行者由 `TeamActor` 起名）：条上写第几版、共几版，「采用这一版」同时丢掉同一轮其余还开着的
//   版本（`siblings`，EditQueue.enqueueReview）。兄弟版只认 `TeamActor.parse` 出来的轮号，不自己拆执行者。
import Agent
import Foundation
import Kernel

/// 「改了什么」里的一行。
struct ReviewChange: Equatable, Sendable {
    /// 这一步动到的最早位置，换算到你现在的作品（采用前的时间线）上；只改画布、登记素材这类没有位置的为 nil。
    let at: Ticks?
    let action: String
    /// 动到的片段：素材文件名或文字内容，几个用「、」连，同名的只写一次；没有片段的为空。
    let object: String
}

/// 审阅条上的一份建议。
struct ReviewItem: Equatable, Sendable {
    let id: Int64
    let title: String
    /// 谁提的（执行者去掉 `agent:` 前缀）。
    let author: String
    let steps: [DraftStep]
    /// 草稿里的素材（新导入的也在），给对象取文件名。
    let assets: [String: Asset]
    /// 采用不了的处数（过期）；0 是能采用。
    let stale: Int
    /// 组队出的第几版；不是组队的为 nil。
    let team: TeamActor.Parts?
    var styleNotes: [String] = []
    var styleStart: Ticks?

    /// 是组队里几版中的一版（一轮只出一版的不算）。
    var isVersion: Bool { (team?.total ?? 1) > 1 }
}

enum ReviewItems {
    /// 当前要审的那份和还排着几份；没有待审的为 nil。
    static func current(_ drafts: [DraftView], seq: Int64? = nil) -> (item: ReviewItem, queued: Int)? {
        let pending = drafts.filter { $0.status == .pending }
        guard let first = pending.min(by: { $0.id < $1.id }) else { return nil }
        return (item(first, seq: seq), pending.count - 1)
    }

    static func item(_ d: DraftView, seq: Int64? = nil) -> ReviewItem {
        let style = d.actor.hasPrefix(StyleCardTrial.actorPrefix)
        let lines = style ? d.title.components(separatedBy: "\n") : [d.title]
        let title = lines[0].trimmingCharacters(in: .whitespacesAndNewlines)
        let conflicts = Set(d.conflicts.map(\.step)).count
        let stale = style && seq.map({ $0 != d.baseline }) == true ? max(1, conflicts) : conflicts
        var item = ReviewItem(id: d.id, title: title.isEmpty ? UIText.reviewUntitled : title, author: author(d.actor),
                              steps: d.steps, assets: d.document?.assets ?? [:], stale: stale,
                              team: TeamActor.parse(d.actor))
        item.styleNotes = Array(lines.dropFirst())
        if style, let step = d.steps.first(where: { $0.name == AddText.name }) {
            item.styleStart = (try? JSONDecoder().decode(AddText.self, from: Data(step.params.utf8)))?.start
        }
        return item
    }

    /// 谁提的：去掉 `agent:` 前缀；组队的只写助手（第几版另写）。
    static func author(_ actor: String) -> String {
        if actor.hasPrefix(StyleCardTrial.actorPrefix) { return "风格卡" }
        if let team = TeamActor.parse(actor) { return team.assistant }
        return actor.hasPrefix("agent:") ? String(actor.dropFirst("agent:".count)) : actor
    }

    /// 同一轮（`round`）里除了 `id` 还开着的版本（起草中、待审的），按 id 排。
    static func siblings(round: String, except id: Int64, in drafts: [DraftView]) -> [Int64] {
        drafts.filter { d in
            d.id != id && (d.status == .open || d.status == .pending) && TeamActor.parse(d.actor)?.round == round
        }.map(\.id).sorted()
    }

    /// 每一步改了什么，一步一行，每步的差异只解一次。草稿里后面的步是在前面的步做完之后的时间线上记的：位置要把
    /// 前面各步在同一条轨道上的平移倒着撤回去，换回你现在的作品上的位置；落在前面插进来的那一段里的，记在插入
    /// 点上。每步都要看前面所有的平移，花费是步数的平方；一份草稿最多 `StoreOptions.draftMaxSteps`（500）步，
    /// 最多二十几万次比较。只在打开清单时算一次，而且不在主线程算（审阅条放到后台队列）。`stop` 每步看一次，返回真就停下，返回已经算出来的那些。
    static func changes(_ item: ReviewItem, stop: () -> Bool = { false }) -> [ReviewChange] {
        var earlier: [Shift] = []
        var out = item.styleNotes.map { ReviewChange(at: nil, action: "风格说明", object: $0) }
        out.reserveCapacity(out.count + item.steps.count)
        for s in item.steps {
            if stop() { break }
            out.append(change(s, assets: item.assets, earlier: &earlier))
        }
        return out
    }

    /// 一步改了什么；这一步的平移接着记进 `earlier`。
    private static func change(_ s: DraftStep, assets: [String: Asset], earlier: inout [Shift]) -> ReviewChange {
        let action = CommandRegistry.standard.action(s.name) ?? s.name
        guard let diff = try? JSONDecoder().decode(Diff.self, from: Data(s.diff.utf8)) else {
            return ReviewChange(at: nil, action: action, object: "")
        }
        let parts = [diff] + diff.group
        let placed = parts.flatMap { $0.removed + $0.added }
        var names: [String] = []
        var seen: Set<String> = []
        // 同一个片段只按它改之前的样子认一次（拿走的排在放上的前面）：改字时写原来的字，不把新字也列进来
        for c in placed.map(\.clip) where seen.insert(c.id).inserted {
            let n = c.title?.text ?? assets[c.asset].map { URL(fileURLWithPath: $0.path).lastPathComponent } ?? c.asset
            if !names.contains(n) { names.append(n) }
        }
        let shifts = parts.flatMap(\.shifts)
        let first = placed.min { $0.clip.start < $1.clip.start }.map { ($0.clip.start, $0.track) }
            ?? shifts.min { $0.from < $1.from }.map { ($0.from, $0.track) }
        let at = first.map { original($0.0, track: $0.1, before: earlier) }
        earlier += shifts
        return ReviewChange(at: at, action: action, object: names.joined(separator: "、"))
    }

    /// 草稿做完 `shifts` 这些平移之后、轨道 `track` 上的时间 `t`，在平移之前是哪里。
    private static func original(_ t: Ticks, track: String, before shifts: [Shift]) -> Ticks {
        var at = t
        for sh in shifts.reversed() where sh.track == track {
            if at >= sh.from + sh.by { at -= sh.by } else if sh.by > 0, at >= sh.from { at = sh.from }
        }
        return at
    }
}

extension Engine {
    func currentReviewItem() -> (item: ReviewItem, queued: Int)? {
        let comparisons = (try? pendingReviewRounds()) ?? []
        let hidden = Set(comparisons.filter(ComparisonReview.isComparison).flatMap(\.draftIDs))
        return ReviewItems.current(liveDrafts().filter { !hidden.contains($0.id) }, seq: lastSeq)
    }
}
