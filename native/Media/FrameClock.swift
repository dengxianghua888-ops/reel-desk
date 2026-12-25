// 整条重编码时成片在哪里起新帧。渲染缓存的段，真起止挪到这些位置上：拼出来的成片和整条渲一帧不多、一帧不少，
// 没有两个样本时间戳相同。
//
// - 走合成器：每个格点 k × frameDuration 一帧（帧长是画布的；空档的黑场、标题也是合成器出，也在格点上）；段的起止
//   取不早于它的第一个格点。纯算术。
// - 单轨直读（RenderLayout：没有标题）：出帧的地方只有这些（和 feedTranscode 一致）——
//   - 出画的片段里：源片各帧（换到时间线上）和片段起点（盖住入点的那帧从片段起点算；入点早于源片第一帧时，
//     第一帧拉到片段起点）。段起止落在片段中间（长片段内部的切点）时，挪到源片下一帧的起点；查源片帧表
//     （SourceCatalog.frameStarts，按文件身份缓存，二分查）。查不到帧表的素材（编辑表不止一段等），挪到片段末尾：
//     这个片段整段算一块，宁可粒度粗也不多帧。
//   - 画面空档里（没有片段，或只有声音、不透明度恒为 0 的片段）：只有空档起点一帧黑场。段起止落在空档中间（声音片段
//     的起止、声音按 10 秒切的切点）时，挪到空档末尾。
// - 切点只由附近的片段和源片决定：改无关的地方，切点不动。缓存键按挪过以后实际渲的区间算（见 SegmentFormat.slots）。
import CoreMedia
import Foundation
import Kernel

struct FrameClock: Sendable {
    /// 视频合成的帧间隔；单轨直读时为 nil。
    let grid: CMTime?
    /// 时间线末尾。
    let end: Ticks
    /// 单轨直读：那条视频轨上带画面的片段（按起点升序，互不重叠）。
    let video: [Clip]
    /// 单轨直读：这些片段的素材的帧起点（轨道时间，升序）。查不到的素材不在表里。
    let starts: [String: [Ticks]]

    /// 按整条时间线的出画方式（`layout`）建。单轨直读时找出那条视频轨上带画面的片段，读它们素材的帧表。
    static func make(_ doc: Document, layout: RenderLayout,
                     hasVideo: (String) async throws -> Bool,
                     frameStarts: (String) async throws -> [Ticks]?) async throws -> FrameClock {
        let end = doc.timelineEnd
        if layout.composed { return FrameClock(grid: layout.frameDuration, end: end, video: [], starts: [:]) }
        var known: [String: Bool] = [:]
        var video: [Clip] = []
        for t in doc.tracks where video.isEmpty {   // 单轨直读时只有一条轨上有画面
            for c in t.mediaClips where !c.alwaysTransparent {
                if known[c.asset] == nil { known[c.asset] = try await hasVideo(c.asset) }
                if known[c.asset]! { video.append(c) }
            }
        }
        var starts: [String: [Ticks]] = [:]
        for asset in Set(video.map(\.asset)) {
            if let table = try await frameStarts(asset) { starts[asset] = table }
        }
        return FrameClock(grid: nil, end: end, video: video, starts: starts)
    }

    /// 不早于 `t` 的第一个出帧位置（至多是时间线末尾）。
    func next(_ t: Ticks) -> CMTime {
        guard t < end else { return MediaTime.cmTime(end) }
        if let grid { return min(Self.time(Self.index(atOrAfter: t, grid), grid), MediaTime.cmTime(end)) }
        let i = SegmentPlan.partition(video) { $0.start > t }
        if i > 0, t < video[i - 1].end {   // 在带画面的片段里
            let c = video[i - 1]
            guard c.start < t else { return MediaTime.cmTime(t) }
            guard let table = starts[c.asset] else { return MediaTime.cmTime(c.end) }   // 不知道帧在哪：不在片段中间切
            let at = c.sourceIn + (t - c.start)
            // 表里第一项（第一个显示出来的帧）不算：入点早于它（开头有空编辑）时，组装把它拉到片段起点、一直盖到它原来的
            // 终点（CompositionBuilder.insertVideo），它原来的起点就不是帧边界；入点不早于它时它本来就不晚于入点。
            let k = max(Self.lowerBound(table, at), 1)
            guard k < table.count, table[k] < c.sourceOut else { return MediaTime.cmTime(c.end) }
            return MediaTime.cmTime(c.start + (table[k] - c.sourceIn))
        }
        // 画面空档 [gs, ge)：只在起点起新帧。
        let gs = i > 0 ? video[i - 1].end : 0, ge = i < video.count ? video[i].start : end
        return MediaTime.cmTime(t > gs ? ge : t)
    }

    /// 第一个不小于 `t` 的下标。
    static func lowerBound(_ sorted: [Ticks], _ t: Ticks) -> Int {
        var lo = 0, hi = sorted.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if sorted[mid] < t { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    static func time(_ k: Int64, _ grid: CMTime) -> CMTime {
        CMTime(value: grid.value * k, timescale: grid.timescale)
    }

    /// 不早于 `t` 的第一个格点的序号：精确整数运算（t × timescale 可能超过 64 位，用 128 位乘除）。
    static func index(atOrAfter t: Ticks, _ grid: CMTime) -> Int64 {
        let num = t.multipliedFullWidth(by: Int64(grid.timescale))
        let den = TimeBase.perSecond * grid.value
        let (q, r) = den.dividingFullWidth((num.high, num.low))
        return r > 0 ? q + 1 : q
    }
}
