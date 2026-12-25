// 属性栏里的画面、音量数值（K-13a 的字段，纯函数，快测覆盖）。存的是整数：位置是千分之一画宽、画高，缩放、
// 不透明度、音量是千分比，旋转是 0.1 度；显示都是它的十分之一，带一位小数（%、°）。
//
// 有关键帧的属性显示播放头这一刻的值：播放头换成素材时间用 `Clip.sourceTime(atTimeline:)`，取值用
// `Clip.value(_:at:)`，界面不自己插值（不变量第 8 条）。播放头不在片段上时显示离它最近的那一头，不让改。
import Foundation
import Kernel

enum EffectField {
    /// 画面那一组，从上到下。
    static let picture: [ClipProperty] = [.x, .y, .scale, .rotation, .opacity]

    static func name(_ p: ClipProperty) -> String {
        switch p {
        case .x: return UIText.propX
        case .y: return UIText.propY
        case .scale: return UIText.propScale
        case .rotation: return UIText.propRotation
        case .opacity: return UIText.propOpacity
        case .volume: return UIText.propVolume
        }
    }

    static func tip(_ p: ClipProperty) -> String {
        switch p {
        case .x: return UIText.tipX
        case .y: return UIText.tipY
        case .scale: return UIText.tipScale
        case .rotation: return UIText.tipRotation
        case .opacity: return UIText.tipOpacity
        case .volume: return UIText.tipVolume
        }
    }

    static func unit(_ p: ClipProperty) -> String { p == .rotation ? "°" : "%" }

    /// 滑块拖得到的一段：常用的范围，比内核允许的窄（位置 −50%…150%、缩放到 400%、旋转正反半圈）；
    /// 数字框能填满内核的范围（`ClipProperty.range`）。
    static func sliderRange(_ p: ClipProperty) -> ClosedRange<Int> {
        switch p {
        case .x, .y: return -500...1500
        case .scale, .volume: return 0...4000
        case .rotation: return -1800...1800
        case .opacity: return 0...1000
        }
    }

    /// 存的整数显示成十分之一：505 → "50.5"，500 → "50"，-15 → "-1.5"。
    static func text(_ v: Int) -> String {
        let sign = v < 0 ? "-" : "", a = v.magnitude
        return a % 10 == 0 ? "\(sign)\(a / 10)" : "\(sign)\(a / 10).\(a % 10)"
    }

    /// 数字框里填的换回存的整数，按十分之一取整、夹到内核的范围里；后面带不带 %、° 都行。不是数返回 nil。
    static func parse(_ s: String, _ p: ClipProperty) -> Int? { parse(s, range: p.range) }

    /// 同上，范围另给；`tenths` 为假时照原样取整（模糊强度）。
    static func parse(_ s: String, range: ClosedRange<Int>, tenths: Bool = true) -> Int? {
        var t = s.trimmingCharacters(in: .whitespaces)
        while let last = t.last, "%％°".contains(last) { t.removeLast() }
        guard let d = Double(t.trimmingCharacters(in: .whitespaces)), d.isFinite else { return nil }
        let v = min(max((d * (tenths ? 10 : 1)).rounded(), Double(range.lowerBound)), Double(range.upperBound))
        return Int(v)
    }

    /// 属性栏上一项现在显示什么、能不能改、改了落在哪个素材时间。
    struct Reading: Equatable {
        let value: Int
        /// 这一项有关键帧（改的是关键帧，不是静态值）。
        let keyed: Bool
        /// 有关键帧、播放头又不在片段上时不让改。
        let editable: Bool
        /// 播放头所在那一帧（夹到片段里）换成的素材时间；那一帧上已有这一项的关键帧时就是它的时间。有关键帧时
        /// 改的就是这一刻。
        let at: Ticks
        /// 播放头在片段上（能打关键帧）。
        var inside = true
        /// 这一帧上有这一项的关键帧时，它的过渡方式（◆ 实心）。
        var key: KeyframeCurve?
    }

    /// 改了一项发什么意图。有关键帧、播放头又不在片段上时不发（nil）：数字框、滑块可能在播放头离开片段之前
    /// 就按住了（边播边改），松手时再看一次。
    static func intent(_ c: Clip, _ p: ClipProperty, _ v: Int, playhead: Ticks, frame: Ticks) -> TimelineIntent? {
        let r = read(c, p, playhead: playhead, frame: frame)
        return r.editable ? .setProperty(clip: c.id, property: p, value: v, at: r.at) : nil
    }

    /// 播放头所在那一帧在时间线上占的一段：画布的帧格从时间线 0 起，往下取整（就是预览、成片正显示的那一帧），
    /// 截在片段里（片段在一帧中间开始或结束时，入点前、出点后裁掉的关键帧不算）。片段外就是播放头那一点。
    /// `frame` 是界面的一帧（画布的帧长，`TimelineSlice.frame(of:)`）。
    static func frameSpan(_ c: Clip, playhead: Ticks, frame: Ticks) -> Range<Ticks> {
        guard playhead >= c.start, playhead < c.end else { return playhead..<playhead }
        let f = max(frame, 1)
        let lo = playhead / f * f
        return max(lo, c.start)..<min(lo + f, c.end)
    }

    /// 这一帧的起点（片段外夹到片段里）换成素材时间（内核换算）；落在这一帧里的关键帧算这一帧的，`at` 就是它的
    /// 时间（跳到某个关键帧上时，它不一定在帧的起点）。值是内核在这一刻的插值。
    static func read(_ c: Clip, _ p: ClipProperty, playhead: Ticks, frame: Ticks) -> Reading {
        let span = frameSpan(c, playhead: playhead, frame: frame)
        let inside = !span.isEmpty
        let pos = inside ? span.lowerBound : playhead < c.start ? c.start : max(c.start, c.end - 1)
        var at = c.sourceTime(atTimeline: pos)
        let keys = c.keys[p]
        let hit = onFrame(c, keys, span).map { keys[$0] }
        if let hit { at = hit.t }
        guard !keys.isEmpty else {
            return Reading(value: c.staticValue(p), keyed: false, editable: true, at: at, inside: inside)
        }
        return Reading(value: Int(c.value(p, at: at).rounded()), keyed: true, editable: inside, at: at, inside: inside,
                       key: hit?.curve)
    }

    // MARK: 关键帧

    /// ◆：这一帧上有这一项的关键帧就删掉，没有就用现在显示的值打一个（头一个就是静态值，画面不跳）。播放头
    /// 不在片段上时不发。
    static func toggleKey(_ c: Clip, _ p: ClipProperty, playhead: Ticks, frame: Ticks) -> TimelineIntent? {
        let r = read(c, p, playhead: playhead, frame: frame)
        guard r.inside else { return nil }
        if r.key != nil { return .removeKeyframe(clip: c.id, property: p, at: r.at) }
        return .setKeyframe(clip: c.id, property: p, at: r.at, value: r.value, curve: nil)
    }

    /// 改这一帧上关键帧的过渡方式（到下一个关键帧怎么变），值不变。这一帧上没有关键帧时不发。
    static func setCurve(_ c: Clip, _ p: ClipProperty, _ curve: KeyframeCurve, playhead: Ticks,
                         frame: Ticks) -> TimelineIntent? {
        let keys = c.keys[p]
        guard let i = onFrame(c, keys, frameSpan(c, playhead: playhead, frame: frame)) else { return nil }
        return .setKeyframe(clip: c.id, property: p, at: keys[i].t, value: keys[i].v, curve: curve)
    }

    // 下面都按关键帧二分（一项的关键帧按 t 升序，换成时间线时间也升序），每次花的工夫跟关键帧个数取对数，
    // 播放头每动一下、每次重画都不整串走一遍（第 1 条）。素材时间换时间线时间调内核。

    /// 第一个时间线时间不早于 `t` 的关键帧下标。
    private static func first(_ c: Clip, _ keys: [Keyframe], atOrAfter t: Ticks) -> Int {
        var lo = 0, hi = keys.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if c.timelineTime(atSource: keys[mid].t) < t { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    /// 落在 `span`（播放头这一帧）里的那个关键帧的下标。
    private static func onFrame(_ c: Clip, _ keys: [Keyframe], _ span: Range<Ticks>) -> Int? {
        let i = first(c, keys, atOrAfter: span.lowerBound)
        return i < keys.count && span.contains(c.timelineTime(atSource: keys[i].t)) ? i : nil
    }

    /// 时间线上 [from, to) 里（也在入点到出点之间）的关键帧位置，各项合在一起、升序；相邻的至少隔 `gap`，挨得
    /// 更近的只留前一个（时间线上的小菱形用）。按 gap 跳着找，个数不超过 (to - from) / gap 乘项数。
    static func keyTimes(_ c: Clip, from: Ticks, to: Ticks, gap: Ticks) -> [Ticks] {
        let lo = max(from, c.start), hi = min(to, c.end), step = max(gap, 1)
        var all: [Ticks] = []
        for p in c.keys.properties {
            let keys = c.keys[p]
            var i = first(c, keys, atOrAfter: lo)
            while i < keys.count {
                let t = c.timelineTime(atSource: keys[i].t)
                guard t < hi else { break }
                all.append(t)
                i = first(c, keys, atOrAfter: t + step)
            }
        }
        var out: [Ticks] = []
        for t in all.sorted() where out.last.map({ t - $0 >= step }) ?? true { out.append(t) }
        return out
    }

    /// 播放头前后最近的关键帧（时间线时间，各项合在一起，只算入点到出点之间的）；落在播放头这一帧里的不算（就
    /// 是正停在上面的那个）。
    static func neighbors(_ c: Clip, playhead: Ticks, frame: Ticks) -> (prev: Ticks?, next: Ticks?) {
        let span = frameSpan(c, playhead: playhead, frame: frame)
        var prev: Ticks?, next: Ticks?
        for p in c.keys.properties {
            let keys = c.keys[p]
            let i = first(c, keys, atOrAfter: min(span.lowerBound, c.end))
            if i > 0, case let t = c.timelineTime(atSource: keys[i - 1].t), t >= c.start { prev = max(prev ?? t, t) }
            let j = first(c, keys, atOrAfter: max(span.upperBound, c.start))
            if j < keys.count, case let t = c.timelineTime(atSource: keys[j].t), t < c.end { next = min(next ?? t, t) }
        }
        return (prev, next)
    }
}
