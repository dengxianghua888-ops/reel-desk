// 时间线的几何（纯函数，快测覆盖）：轨道怎么排、哪些片段看得见、点在哪儿、吸附到哪儿、拖动和裁切松手时
// 该发什么样的命令。都只用切片（TimelineSlice），按时间二分，不扫全部片段。坐标原点在片段区左上角，y 向下。
import CoreGraphics
import Foundation
import Kernel

enum TimelineMetrics {
    /// 刻度尺高（10 第 4.1 节）。
    static let ruler: CGFloat = 24
    /// 轨道头宽（11 E6）。
    static let header: CGFloat = 132
    static let videoRow: CGFloat = 56
    static let textRow: CGFloat = 32
    static let rowGap: CGFloat = 2
    /// 片段两端多宽算裁切把手。
    static let edge: CGFloat = 6
    /// 离吸附点几个点以内就贴上。
    static let snap: CGFloat = 8
    /// 按住移动超过几个点才算拖动（11 第 1.2 节）。
    static let dragStart: CGFloat = 3
    /// 刻度标签之间至少隔多少点（11 E4）。
    static let tickSpacing: CGFloat = 60
}

/// 一行轨道在哪儿。
struct TrackRow: Equatable {
    let index: Int
    let track: SliceTrack
    let y: CGFloat
    let height: CGFloat
}

/// 看得见的一块：一个片段，或者挤在一起、窄得分不清的好几个片段合成的一块（`count` 是几个，`item` 是第一个）。
struct ClipBox: Equatable {
    let track: String
    let item: SliceClip
    var rect: CGRect
    var count = 1
}

enum ClipPart: Equatable { case body, inEdge, outEdge }

enum TimelineHit: Equatable {
    case ruler(Ticks)
    case clip(track: String, id: String, part: ClipPart)
    case empty(track: String?, at: Ticks)
}

struct TimelineLayout {
    let slice: TimelineSlice
    let scale: TimelineScale
    /// 轨道区竖着滚了多少（刻度尺不动，轨道往上走）。
    var scrollY: CGFloat = 0

    var rows: [TrackRow] {
        var y = TimelineMetrics.ruler - scrollY
        return slice.tracks.enumerated().map { i, t in
            let h = Self.height(t.kind)
            defer { y += h + TimelineMetrics.rowGap }
            return TrackRow(index: i, track: t, y: y, height: h)
        }
    }

    static func height(_ kind: TrackKind) -> CGFloat {
        kind == .text ? TimelineMetrics.textRow : TimelineMetrics.videoRow
    }

    /// 轨道全摆开多高（不含刻度尺）。
    var contentHeight: CGFloat {
        slice.tracks.reduce(0) { $0 + Self.height($1.kind) + TimelineMetrics.rowGap }
    }

    /// 高 `height` 的视图里轨道区最多能往上滚多少。
    func maxScroll(height: CGFloat) -> CGFloat {
        max(0, TimelineMetrics.ruler + contentHeight - height)
    }

    func rect(_ c: Clip, in row: TrackRow) -> CGRect {
        let x0 = scale.x(c.start), x1 = scale.x(c.end)
        return CGRect(x: x0, y: row.y, width: max(x1 - x0, 1), height: row.height)
    }

    /// 宽 `width` 的视口里要画的块：每行二分找第一个，往后取到出视口为止。窄于 `thin` 点、又和前一块挨着
    /// （缝不到一个点）的片段并进前一块，所以一行最多约 `width` 块，跟片段数无关。
    func visible(width: CGFloat) -> [ClipBox] {
        let range = scale.visible(width: width)
        let thin: CGFloat = 2
        var out: [ClipBox] = []
        for row in rows {
            let clips = row.track.clips
            var i = firstEnding(after: range.lowerBound, in: clips)
            var run: ClipBox?
            while i < clips.count, clips[i].clip.start < range.upperBound {
                let r = rect(clips[i].clip, in: row)
                if var last = run, r.width < thin, last.count > 1 || last.rect.width < thin, r.minX - last.rect.maxX < 1 {
                    last.rect = last.rect.union(r)
                    last.count += 1
                    run = last
                } else {
                    if let last = run { out.append(last) }
                    run = ClipBox(track: row.track.id, item: clips[i], rect: r)
                }
                i += 1
            }
            if let last = run { out.append(last) }
        }
        return out
    }

    /// 点 `p` 落在哪儿。片段两端 `edge` 点以内是裁切把手（片段太窄时把手缩到三分之一宽），把手往外也伸出
    /// 同样宽。指针落在哪个片段里，就用哪个片段的把手：两段挨着时，剪点左边是前一段的出点、右边是后一段的
    /// 入点；只有落在片段外面（空隙里）才看伸出来的把手。
    func hit(_ p: CGPoint) -> TimelineHit {
        let t = scale.time(p.x)
        if p.y < TimelineMetrics.ruler { return .ruler(max(0, t)) }
        guard let row = row(at: p.y) else { return .empty(track: nil, at: t) }
        let clips = row.track.clips
        // 把手可能伸出片段一点：从 t 往前多看一个把手宽
        let slack = scale.ticks(TimelineMetrics.edge)
        var i = firstEnding(after: t - slack, in: clips)
        var outside: TimelineHit?
        while i < clips.count, clips[i].clip.start <= t + slack {
            let r = rect(clips[i].clip, in: row)
            let grab = min(TimelineMetrics.edge, r.width / 3)
            let id = clips[i].clip.id
            if p.x >= r.minX, p.x < r.maxX {
                if p.x <= r.minX + grab { return .clip(track: row.track.id, id: id, part: .inEdge) }
                if p.x >= r.maxX - grab { return .clip(track: row.track.id, id: id, part: .outEdge) }
                return .clip(track: row.track.id, id: id, part: .body)
            }
            if outside == nil, p.x >= r.minX - grab, p.x < r.maxX + grab {
                outside = .clip(track: row.track.id, id: id, part: p.x < r.minX ? .inEdge : .outEdge)
            }
            i += 1
        }
        return outside ?? .empty(track: row.track.id, at: t)
    }

    /// `y` 处是哪一行（拖到哪条轨道上）。
    /// 刻度尺下面才有轨道（滚上去压在刻度尺底下的不算）。
    func row(at y: CGFloat) -> TrackRow? {
        guard y >= TimelineMetrics.ruler else { return nil }
        return rows.first { y >= $0.y && y < $0.y + $0.height }
    }

    private func firstEnding(after t: Ticks, in clips: [SliceClip]) -> Int {
        var lo = 0, hi = clips.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if clips[mid].clip.end > t { hi = mid } else { lo = mid + 1 }
        }
        return lo
    }

    /// 刻度：从一帧（画布的）或多少秒一格里挑一个，让标签之间至少隔 `tickSpacing` 点。
    func ticks(width: CGFloat) -> (step: Ticks, marks: [Ticks]) {
        let frame = Double(slice.frame) / Double(TimeBase.perSecond)
        let choices = [frame] + [0.1, 0.5, 1, 2, 5, 10, 30, 60, 120, 300, 600, 1800, 3600].filter { $0 > frame }
        let seconds = choices.first { $0 * scale.pointsPerSecond >= Double(TimelineMetrics.tickSpacing) } ?? 3600
        let step = seconds == frame ? slice.frame : Ticks(seconds * Double(TimeBase.perSecond))
        let range = scale.visible(width: width)
        var t = (range.lowerBound / step) * step
        var marks: [Ticks] = []
        while t < range.upperBound {
            marks.append(t)
            t += step
        }
        return (step, marks)
    }
}

/// 吸附点：切片里的剪点（片段起止）、播放头、0。拖动开始时建一次，排好序二分找最近的。
struct Snapper {
    let points: [Ticks]

    init(slice: TimelineSlice, excluding id: String?, playhead: Ticks?) {
        var p: [Ticks] = [0]
        if let playhead { p.append(playhead) }
        for t in slice.tracks {
            for c in t.clips where c.clip.id != id {
                p.append(c.clip.start)
                p.append(c.clip.end)
            }
        }
        points = Array(Set(p)).sorted()
    }

    /// 离 `t` 最近、不超过 `within` 的吸附点。
    func nearest(_ t: Ticks, within: Ticks) -> Ticks? {
        var lo = 0, hi = points.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if points[mid] < t { lo = mid + 1 } else { hi = mid }
        }
        let near = [lo - 1, lo].filter { $0 >= 0 && $0 < points.count }.map { points[$0] }
        guard let best = near.min(by: { abs($0 - t) < abs($1 - t) }), abs(best - t) <= within else { return nil }
        return best
    }
}

/// 拖动、裁切、剃刀的算式：输入手势移了多少，输出松手时要发的命令参数和吸附线。
enum TimelineEdit {
    /// 对到帧格（从时间线 0 起，每格 `frame`）上最近的一格。
    static func quantize(_ t: Ticks, frame: Ticks) -> Ticks {
        let f = max(frame, 1)
        return Ticks((Double(t) / Double(f)).rounded()) * f
    }

    /// 移动：横向移了 `dx` 点。新起点对到帧格、不小于 0；吸附时片段起点或终点贴到最近的点。
    static func move(_ item: SliceClip, dx: CGFloat, scale: TimelineScale, snapper: Snapper?)
        -> (start: Ticks, guide: Ticks?) {
        let c = item.clip
        var start = max(0, quantize(c.start + scale.ticks(dx), frame: item.frame))
        guard let snapper else { return (start, nil) }
        let within = scale.ticks(TimelineMetrics.snap)
        let a = snapper.nearest(start, within: within)
        let b = snapper.nearest(start + c.duration, within: within)
        let da = a.map { abs($0 - start) } ?? .max
        let db = b.map { abs($0 - (start + c.duration)) } ?? .max
        if let a, da <= db {
            start = a
            return (start, a)
        }
        if let b, b - c.duration >= 0 {
            start = b - c.duration
            return (start, b)
        }
        return (start, nil)
    }

    /// 裁切：拖动 `edge` 横向移了 `dx` 点，返回 trim_clip 的 by（0 表示不动）和吸附线。夹在允许的范围里：
    /// 入点不小于 0、出点不超过素材长、至少留一帧；不波纹时不压到相邻片段，片段不跑到 0 前面。
    static func trim(_ item: SliceClip, edge: ClipPart, dx: CGFloat, ripple: Bool, neighbors: (before: Ticks?, after: Ticks?),
                     scale: TimelineScale, snapper: Snapper?) -> (by: Ticks, guide: Ticks?) {
        let c = item.clip
        // 动的那条边现在在时间线上的哪儿；挪到的地方对到帧格
        let moving: Ticks = edge == .inEdge ? c.start : c.end
        var by = quantize(moving + scale.ticks(dx), frame: item.frame) - moving
        var guide: Ticks?
        if let snapper, let s = snapper.nearest(moving + by, within: scale.ticks(TimelineMetrics.snap)) {
            by = s - moving
            guide = s
        }
        var lo: Ticks, hi: Ticks
        if edge == .inEdge {
            lo = -c.sourceIn
            hi = c.duration - item.frame
            if !ripple {
                lo = max(lo, -c.start)
                if let before = neighbors.before { lo = max(lo, before - c.start) }
            }
        } else {
            lo = item.frame - c.duration
            hi = item.sourceLength == .max ? .max / 4 : item.sourceLength - c.sourceOut
            if !ripple, let after = neighbors.after { hi = min(hi, after - c.end) }
        }
        let clamped = min(max(by, lo), max(lo, hi))
        if clamped != by { guide = nil }
        return (clamped, guide)
    }

    /// 剃刀点在 `x`：分割点（对到帧格），要在片段内部，不在就是 nil。
    static func split(_ item: SliceClip, x: CGFloat, scale: TimelineScale) -> Ticks? {
        let c = item.clip
        let at = quantize(scale.time(x), frame: item.frame)
        return at > c.start && at < c.end ? at : nil
    }

    /// 片段放到 `track` 的 [start, start + length) 放得下吗（不压到别的片段，自己除外）。轨道在切片里是抽样的
    /// 就不知道，算放得下，交给内核核对。
    static func fits(_ id: String, start: Ticks, length: Ticks, on track: SliceTrack) -> Bool {
        guard !track.sampled else { return true }
        let end = start + length
        let clips = track.clips
        var lo = 0, hi = clips.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if clips[mid].clip.end > start { hi = mid } else { lo = mid + 1 }
        }
        var i = lo
        while i < clips.count, clips[i].clip.start < end {
            if clips[i].clip.id != id { return false }
            i += 1
        }
        return true
    }

    /// 同一轨道上紧挨着 `id` 的前一个片段的终点、后一个片段的起点（在切片里找）。
    static func neighbors(of id: String, in track: SliceTrack) -> (before: Ticks?, after: Ticks?) {
        guard let i = track.clips.firstIndex(where: { $0.clip.id == id }) else { return (nil, nil) }
        let before = i > 0 ? track.clips[i - 1].clip.end : nil
        let after = i + 1 < track.clips.count ? track.clips[i + 1].clip.start : nil
        return (before, after)
    }
}
