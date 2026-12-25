// 时间线的视口和切片（纯函数，快测覆盖）。
//
// 时间线不长期拿整份文档：引擎外留着文档副本，下一条命令就会写时复制，耗时随片段数涨（#138）。文档一变，
// 界面取一次文档，用 `TimelineSlice.make` 切出「可见范围加左右余量」里的片段，随即放掉文档；画图、点选、吸附
// 都只用切片。每条轨道的片段按起点排好、互不重叠（终点也有序），所以按时间范围二分就找到起止，不扫整条轨道。
// 片段比像素还密时（缩得很小），每一列像素只取盖住它的那一个片段：切片大小只跟视口宽度有关，跟工程多大无关
// （不变量第 1 条）。
//
// 界面里只有一种「帧」：成片画布的帧长，帧格从时间线 0 起（预览、导出按它出帧）。拖动、裁切、剃刀对到这个帧格，
// 关键帧的「这一帧」、时间码、刻度尺的帧都按它；不用素材自己的帧率（24 帧的素材放进 60 帧的画布，按 60 帧算）。
import CoreGraphics
import Foundation
import Kernel

/// 视口：左边是哪个时间，每秒多少点。
struct TimelineScale: Equatable, Sendable {
    var origin: Ticks
    var pointsPerSecond: Double

    static let minPointsPerSecond = 0.02
    static let maxPointsPerSecond = 2400.0

    init(origin: Ticks = 0, pointsPerSecond: Double = 80) {
        self.origin = max(0, origin)
        self.pointsPerSecond = min(max(pointsPerSecond, Self.minPointsPerSecond), Self.maxPointsPerSecond)
    }

    /// 时间 → 横坐标（片段区左边为 0）。
    func x(_ t: Ticks) -> CGFloat {
        CGFloat(Double(t - origin) / Double(TimeBase.perSecond) * pointsPerSecond)
    }

    /// 横坐标 → 时间。
    func time(_ x: CGFloat) -> Ticks { origin + ticks(x) }

    /// 多少点对应多少时间。
    func ticks(_ points: CGFloat) -> Ticks {
        Ticks((Double(points) / pointsPerSecond * Double(TimeBase.perSecond)).rounded())
    }

    /// 宽 `width` 点的视口看得见的时间范围。
    func visible(width: CGFloat) -> Range<Ticks> { origin..<(origin + max(1, ticks(width))) }

    /// 以横坐标 `x` 处为中心缩放 `factor` 倍（那一处的时间不动）。
    func zoomed(by factor: Double, at x: CGFloat) -> TimelineScale {
        let anchor = time(x)
        var s = TimelineScale(origin: 0, pointsPerSecond: pointsPerSecond * factor)
        s.origin = max(0, anchor - s.ticks(x))
        return s
    }

    /// 平移 `dx` 点（向右为正，看后面的内容）。
    func panned(by dx: CGFloat) -> TimelineScale {
        TimelineScale(origin: origin + ticks(dx), pointsPerSecond: pointsPerSecond)
    }

    /// 让 `duration` 正好放进 `width` 点（留一点右边距）；空工程按 10 秒算。
    static func fit(duration: Ticks, width: CGFloat) -> TimelineScale {
        let seconds = max(Double(duration) / Double(TimeBase.perSecond), 10)
        return TimelineScale(origin: 0, pointsPerSecond: Double(max(width, 1)) * 0.95 / seconds)
    }
}

enum TrackKind: Equatable, Sendable { case video, text }

/// 切片里的一个片段，带画它、裁它要用的素材信息。
struct SliceClip: Equatable, Sendable {
    var clip: Clip
    /// 显示的名字：素材文件名，文字片段是文字内容。
    var name: String
    /// 素材总长（出点不能超过它）；文字片段和静图没有上限，记成 `Ticks.max`。
    var sourceLength: Ticks
    /// 界面的一帧：画布的帧长（`TimelineSlice.frame(of:)`），每个片段都一样。
    var frame: Ticks
    /// 有声音（能调音量）：文字片段和没有音频的素材没有。
    var hasAudio = false
    /// 有画面（能加蒙版、模糊）：文字片段有，纯音频的素材没有。
    var hasPicture = false
}

/// 一个片段和它在哪条轨道上。
struct PlacedClip: Equatable, Sendable {
    let track: String
    let item: SliceClip
}

struct SliceTrack: Equatable, Sendable {
    let id: String
    let kind: TrackKind
    /// 按起点排好。`sampled` 时只是每列像素的代表，不是这段里的全部片段。
    let clips: [SliceClip]
    let sampled: Bool
}

/// 文档在一段时间范围里的样子。只有切片，不拿文档。
struct TimelineSlice: Equatable, Sendable {
    /// 切的是哪段时间（可见范围加余量）。
    let range: Range<Ticks>
    let tracks: [SliceTrack]
    /// 整个工程多长（最后一个片段的终点）。
    let duration: Ticks
    /// 界面的一帧（画布的帧长）。
    var frame: Ticks = TimelineSlice.defaultFrame

    static let empty = TimelineSlice(range: 0..<1, tracks: [], duration: 0)

    /// 时间线上还没有画面（内核给不出画布）时的一帧：1/30 秒。
    static let defaultFrame = TimeBase.perSecond / 30

    /// 界面的一帧：成片画布的帧长（内核 `renderCanvas`，定过的画布或按素材推算的），换成 flick 用内核的
    /// `FrameDuration.ticks`（帧长换 flick 只有那一处，不溢出）。没有画布、帧长不是正数时按 1/30 秒。
    static func frame(of doc: Document) -> Ticks {
        guard let t = doc.renderCanvas?.frameDuration.ticks, t > 0 else { return defaultFrame }
        return t
    }

    /// 从文档切出 `range` 里的片段。`columns` 是这段范围占多少列像素：一条轨道在这段里的片段多过它的 2 倍，
    /// 就改成每列取一个代表（二分找盖住那一列的片段）。
    static func make(_ doc: Document, range: Range<Ticks>, columns: Int) -> TimelineSlice {
        let cols = max(columns, 1)
        var names = AssetNames(doc)
        let tracks = doc.tracks.map { track -> SliceTrack in
            let clips = track.clips
            let kind: TrackKind = clips.first?.title != nil ? .text : .video
            let lo = firstEnding(after: range.lowerBound, in: clips)
            let hi = firstStarting(atOrAfter: range.upperBound, in: clips)
            guard lo < hi else { return SliceTrack(id: track.id, kind: kind, clips: [], sampled: false) }
            if hi - lo <= 2 * cols {
                return SliceTrack(id: track.id, kind: kind, clips: clips[lo..<hi].map { names.item($0) }, sampled: false)
            }
            var picked: [SliceClip] = []
            picked.reserveCapacity(cols)
            var last = lo - 1
            let step = Double(range.count) / Double(cols)
            for c in 0..<cols {
                let t = range.lowerBound + Ticks(Double(c) * step)
                // 只在上一个代表之后、这段的尾巴之前找
                let i = firstEnding(after: t, in: clips, from: last + 1, to: hi)
                guard i < hi else { break }
                // 这一列里没有片段（空隙），这列不取
                guard Double(clips[i].start) < Double(t) + step else { continue }
                picked.append(names.item(clips[i]))
                last = i
            }
            return SliceTrack(id: track.id, kind: kind, clips: picked, sampled: true)
        }
        return TimelineSlice(range: range, tracks: tracks, duration: doc.tracks.map(\.end).max() ?? 0, frame: names.frame)
    }

    /// 按 id 找一个片段（选中的片段可能滚出了切片，属性栏照样要显示它）。
    static func placed(_ doc: Document, _ id: String) -> PlacedClip? {
        guard let (track, clip) = doc.clip(id) else { return nil }
        var names = AssetNames(doc)
        return PlacedClip(track: track, item: names.item(clip))
    }

    /// 素材名、长度、有没有声音和画面：每个素材只算一次。帧长是画布的，整份文档一个。
    private struct AssetNames {
        let doc: Document
        let frame: Ticks
        var known: [String: (name: String, length: Ticks, audio: Bool, picture: Bool)] = [:]

        init(_ doc: Document) {
            self.doc = doc
            frame = TimelineSlice.frame(of: doc)
        }

        mutating func item(_ c: Clip) -> SliceClip {
            if let title = c.title {
                return SliceClip(clip: c, name: title.text, sourceLength: .max, frame: frame, hasPicture: true)
            }
            if let k = known[c.asset] {
                return SliceClip(clip: c, name: k.name, sourceLength: k.length, frame: frame, hasAudio: k.audio,
                                 hasPicture: k.picture)
            }
            let asset = doc.assets[c.asset]
            let k = (name: asset.map { URL(fileURLWithPath: $0.path).lastPathComponent } ?? c.asset,
                     length: asset.map { $0.media.still ? .max : $0.media.duration } ?? c.sourceOut,
                     audio: asset?.media.hasAudio ?? false,
                     picture: asset.map { $0.media.width > 0 && $0.media.height > 0 } ?? false)
            known[c.asset] = k
            return SliceClip(clip: c, name: k.name, sourceLength: k.length, frame: frame, hasAudio: k.audio,
                             hasPicture: k.picture)
        }
    }

    /// 第一个终点在 `t` 之后的片段下标（片段终点有序）；没有就是 `count`。
    static func firstEnding(after t: Ticks, in clips: [Clip], from: Int = 0, to: Int? = nil) -> Int {
        var lo = from, hi = to ?? clips.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if clips[mid].end > t { hi = mid } else { lo = mid + 1 }
        }
        return lo
    }

    /// 第一个起点不早于 `t` 的片段下标。
    static func firstStarting(atOrAfter t: Ticks, in clips: [Clip]) -> Int {
        var lo = 0, hi = clips.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if clips[mid].start >= t { hi = mid } else { lo = mid + 1 }
        }
        return lo
    }

    /// 这一片还盖得住 `visible` 吗（切片两边留了余量，滚出余量才要重切）。
    func covers(_ visible: Range<Ticks>) -> Bool {
        range.lowerBound <= visible.lowerBound && visible.upperBound <= range.upperBound
    }

    /// 看 `visible` 时该切哪一段：左右各多切一个视口宽。
    static func wanted(for visible: Range<Ticks>) -> Range<Ticks> {
        let w = visible.count
        return max(0, visible.lowerBound - Ticks(w))..<(visible.upperBound + Ticks(w))
    }

    func clip(_ id: String) -> (track: SliceTrack, clip: SliceClip)? {
        for t in tracks { if let c = t.clips.first(where: { $0.clip.id == id }) { return (t, c) } }
        return nil
    }
}

/// 时间码「时:分:秒:帧」（11 E1）。
enum Timecode {
    static func string(_ t: Ticks, frame: Ticks) -> String {
        let f = max(frame, 1)
        let perSecond = TimeBase.perSecond
        let total = max(t, 0)
        let seconds = total / perSecond
        let frames = (total % perSecond) / f
        return String(format: "%02lld:%02lld:%02lld:%02lld", seconds / 3600, seconds / 60 % 60, seconds % 60, frames)
    }

    /// 刻度尺上的标签：「0:05」，过了一小时「1:02:05」；一格不到 1 秒时再带帧（按 `frame`）「0:05:12」。
    static func ruler(_ t: Ticks, step: Ticks, frame: Ticks) -> String {
        let s = max(t, 0) / TimeBase.perSecond
        var text = s >= 3600 ? String(format: "%lld:%02lld:%02lld", s / 3600, s / 60 % 60, s % 60)
                             : String(format: "%lld:%02lld", s / 60, s % 60)
        if step < TimeBase.perSecond {
            text += String(format: ":%02lld", (max(t, 0) % TimeBase.perSecond) / max(frame, 1))
        }
        return text
    }
}
