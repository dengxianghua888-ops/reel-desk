// 并排比（S21）：组队出的几版（或任意几份草稿）各改了什么，给界面并排放。
//
// 花费跟草稿步数走，不随工程长度涨（第 1 条）：成片时长和片段数取草稿文档已有的汇总（`clipCount`、各轨最后一条的
// 结束），改了哪些片段从草稿各步的差异里算（差异是片段级的：拿走、平移、放上），不遍历整条工程。
// 采用、丢弃之后草稿不再带步骤和文档，这时只给状态。草稿事件（`DraftWatch`）来了用 `refresh` 只重算事件里的那几版；
// 组队交完以后各版的状态也看这里。
import Foundation
import Kernel

public struct VersionSummary: Sendable, Equatable {
    public var draft: Int64
    public var actor: String
    public var status: DraftStatus
    /// 过期了（工程在这期间变了），采用不了。
    public var stale: Bool
    public var steps: Int
    /// 成片时长（flick）和片段数；草稿已关掉、没有文档时为 nil。
    public var duration: Ticks?
    public var clipCount: Int?
    public var canvasChanged: Bool
    public var canvas: CanvasChange?
    /// 新放上的、拿掉的、改过的片段 id（改过包括挪位置、裁切、改效果），各自按 id 排。
    public var added: [String]
    public var removed: [String]
    public var changed: [String]
    /// 原有片段在草稿各步里显式改变时间线位置或轨道的 id。
    public var moved: [String]
    /// 波纹平移带动的片段数（差异里只记一截，不逐个列）。
    public var shifted: Int
}

public enum Compare {
    /// 按给的顺序回各草稿的汇总；查不到的草稿跳过。
    public static func summarize(_ drafts: [Int64], endpoint: any CommandEndpoint) async throws -> [VersionSummary] {
        var out: [VersionSummary] = []
        for id in drafts {
            guard let view = try await endpoint.draft(id) else { continue }
            let changes = try changes(view.steps)
            var stale = !view.conflicts.isEmpty
            if let team = TeamActor.parse(view.actor), let comparison = endpoint as? any ComparisonEndpoint,
               let round = try await comparison.reviewRound(team.round), round.draftIDs.contains(id) {
                stale = stale || round.state == .stale
            }
            out.append(VersionSummary(
                draft: id, actor: view.actor, status: view.status, stale: stale, steps: view.steps.count,
                duration: view.document.map { $0.tracks.map(\.end).max() ?? 0 }, clipCount: view.document?.clipCount,
                canvasChanged: changes.canvas != nil, canvas: changes.canvas, added: changes.added, removed: changes.removed,
                changed: changes.changed, moved: changes.moved,
                shifted: changes.shifted))
        }
        return out
    }

    /// 一批草稿事件之后更新并排比：只重算事件里的那几版（漏过事件时全部），别的原样留着；查不到了的去掉。
    public static func refresh(_ shown: [VersionSummary], _ r: DraftReread,
                               endpoint: any CommandEndpoint) async throws -> [VersionSummary] {
        var out: [VersionSummary] = []
        for v in shown { out += r.covers(v.draft) ? try await summarize([v.draft], endpoint: endpoint) : [v] }
        return out
    }

    struct Changes {
        var added: [String] = [], removed: [String] = [], changed: [String] = [], moved: [String] = []
        var shifted = 0
        var canvas: CanvasChange?
    }

    /// 各步差异按顺序过一遍：草稿里新放上又拿掉的不算；原有的拿掉再放上（同一个 id）算改过。
    static func changes(_ steps: [DraftStep]) throws -> Changes {
        enum Mark { case added, removed, changed, gone }
        var marks: [String: Mark] = [:]
        var first: [String: Placed] = [:], last: [String: Placed] = [:]
        var out = Changes()
        func walk(_ d: Diff) {
            guard d.group.isEmpty else { return d.group.forEach(walk) }
            if let canvas = d.canvas {
                if out.canvas == nil { out.canvas = canvas } else { out.canvas?.new = canvas.new }
            }
            for p in d.removed {
                first[p.clip.id] = first[p.clip.id] ?? p
                marks[p.clip.id] = marks[p.clip.id] == .added ? .gone : .removed
            }
            out.shifted += d.shifts.reduce(0) { $0 + $1.count }
            for p in d.added {
                last[p.clip.id] = p
                switch marks[p.clip.id] {
                case .removed?: marks[p.clip.id] = .changed
                case nil, .gone?: marks[p.clip.id] = .added
                case .added?, .changed?: break
                }
            }
        }
        for step in steps { walk(try JSONDecoder().decode(Diff.self, from: Data(step.diff.utf8))) }
        for (id, mark) in marks.sorted(by: { $0.key < $1.key }) {
            switch mark {
            case .added: out.added.append(id)
            case .removed: out.removed.append(id)
            case .changed:
                out.changed.append(id)
                if let a = first[id], let b = last[id], a.track != b.track || a.clip.start != b.clip.start {
                    out.moved.append(id)
                }
            case .gone: break
            }
        }
        if let canvas = out.canvas, canvas.old == canvas.new { out.canvas = nil }
        return out
    }
}
