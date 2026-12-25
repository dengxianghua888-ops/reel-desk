// 渲染缓存的分段：时间线在所有片段（含标题）的起止处切开，每段里各条轨道上的片段都不变；有素材的段超过目标粒度（默认
// 10 秒）再切，切点落在最下面那层素材的源片时间 0、10、20… 秒上。按源片时间切，分割、裁切长片段只换掉切点两边的两段，
// 后面的段配方不变，缓存照样命中。没有素材的段（空档、只有标题）不再切：整条渲时那里本来就只出很少几帧。
// 这里切的是「名义」起止；渲和拼时真起止挪到整条渲时出帧的地方（FrameClock），段尾不一定正好落在整 10 秒。
// 转场窗口（内核的 `Document.transitionWindow`）的两条边也切开：窗口里的段（blended）这一版不进缓存，导出时当场用整条
// 合成渲，后台不渲（已知限制：要缓存就得把前后两片连同余量、停帧一起截出来单独渲，以后单做）。窗口外的段不受转场影响，
// 照常缓存；截出来单独渲时片段上的转场去掉（SegmentRender 的 excerpt）。
//
// 每段有一份「配方」，用排除法：每层 = 素材的文件身份（整条登记去掉 id、路径、书签、修改时间）+ 内核规范编码的整个片段
// 去掉排除清单里的字段（id、start；入出点换成截进这一段以后的入点、起点和长度；只管声音的字段），标题同样。
// 以后片段、素材加了字段，不用改这里就进配方：漏排除一项最多多一次不命中，不会拿旧画面当命中。带标题的再加画标题的版本
// （TitleArt.version）和 macOS 大版本（系统字形随系统更新会变）。套了 LUT 的再加 LUT 素材的文件身份（换了 LUT 文件就变）。配方和段在时间线上的位置、片段 id、素材路径、修改时间都
// 无关：波纹删除后面整体前移、重命名素材文件，缓存照样命中。配方能对任一区间算（recipeText(in:from:to:)）：缓存键按段
// 实际渲的区间 [真起, 真止) 算配方，加输出格式和真长度（见 SegmentRender.swift）。
//
// 改一刀不重排整条（update）：按日志里这一步的差异（拿走、平移、放上）找出动过的时间范围，并上内核跟着这次提交发出来的
// 转场窗口（EngineChange.windows：改前那段先记、跟着平移换算，改后那段最后记；变更流里并过的没有窗口，按并过的那条的
// range 失效，慢但对），连同左右各一个邻段、再扩到最近的片段起止，只重算这一块；平移那一截后面只有被平移的这条轨道时，后面的段只挪位置不重算。平移点之后别的轨道上还有东西
// （比如末尾有标题），叠放关系变了，从平移点重算到尾。重算后核对段首尾相接、盖满整条，对不上就整条重排（兜底，不该发生）。
import CryptoKit
import Foundation
import Kernel

/// 时间线上的一段 [start, end)：里面每条轨道上的片段都不变。
public struct RenderSegment: Sendable, Equatable {
    public let start: Ticks
    public let end: Ticks
    /// 配方的 SHA-256（十六进制）。
    public let recipe: String
    /// 段里有没有标题。
    public let titled: Bool
    /// 段落在转场窗口里：不进缓存，导出时当场渲，后台不渲。
    public let blended: Bool
    public var length: Ticks { end - start }
}

/// 算配方时记下的编码：片段按整个值记（值一样编码就一样，可以跨多次计算留着）；素材按 id 记，只在一次计算里算数
/// （换了文件 id 不变）。
struct RecipeMemo {
    var clips: [Clip: String] = [:]
    var assets: [String: String] = [:]
}

public struct SegmentPlan: Sendable {
    /// 段的目标粒度 10 秒：改一处最多重渲 10 秒左右，单段渲染也能很快让出机器。
    public static let maxLength: Ticks = 10 * TimeBase.perSecond
    /// 配方的版本：分段规则、配方算法、渲染管线改了就加一，旧缓存不再命中。
    static let version = 2
    /// 不进配方的片段字段，按内核编码里的键名：id、start；in、out（sourceIn、sourceOut）换成段里实际用到的入点
    /// （配方里的 in，段长是 len）；volume 只管声音，缓存只存画面；transition 只管窗口里那一截，窗口里的段不进缓存，
    /// 窗口外的画面和没加转场一样（加、改转场不让窗口外的缓存作废）。transform、mask、blur、grade、keys 这些画面字段
    /// 都进配方。
    static let excludedClipFields: Set<String> = ["id", "start", "in", "out", "volume", "transition"]
    /// 片段关键帧（keys）里只管声音的属性。
    static let audioOnlyKeyframes: Set<String> = ["volume"]
    /// 不进配方的素材字段：id、路径、书签、修改时间不改画面（同一个文件挪了、碰了一下修改时间，缓存照样命中）。
    static let excludedAssetFields: Set<String> = ["id", "path", "bookmark", "modified"]

    /// 这份方案的目标粒度。
    public let length: Ticks
    public private(set) var segments: [RenderSegment]
    /// 上一次建或更新时重算了几段（「改一刀不重排整条」看它）。
    public private(set) var recomputed: Int
    /// 兜底整条重排过几次（应当一直是 0）。
    public private(set) var fullRebuilds = 0

    public init(_ doc: Document, length: Ticks = SegmentPlan.maxLength) {
        self.length = max(1, length)
        segments = Self.build(doc, from: 0, to: doc.timelineEnd, length: self.length)
        recomputed = segments.count
    }

    /// 段配方的原文（算 SHA-256 之前）。
    public static func recipeText(_ seg: RenderSegment, in doc: Document) -> String {
        recipeText(in: doc, from: seg.start, to: seg.end)
    }

    /// 时间线上任一区间 [p, q) 的配方原文：和它相交的片段、标题都算进去（渲染缓存的键按段实际渲的区间算，见 SegmentRender）。
    public static func recipeText(in doc: Document, from p: Ticks, to q: Ticks) -> String {
        var memo = RecipeMemo()
        return text(p, q, doc, &memo)
    }

    /// 同上，各轨道上和 [p, q) 相交的片段直接给（按轨道先后，轨道里按时间先后）。素材身份从 `doc` 里查。
    public static func recipeText(_ tracks: [[Clip]], from p: Ticks, to q: Ticks, in doc: Document) -> String {
        var memo = RecipeMemo()
        return text(p, q, tracks, doc, &memo)
    }

    // MARK: 全量切段

    /// 切 [lo, hi)。lo、hi 必须是片段起止（或 0、时间线末尾），切出来才和整条切时一样。
    static func build(_ doc: Document, from lo: Ticks, to hi: Ticks, length: Ticks) -> [RenderSegment] {
        guard hi > lo else { return [] }
        let spans = doc.tracks.map { overlapping($0.clips, lo, hi) }
        var cuts: Set<Ticks> = [lo, hi]
        var windows: [Range<Ticks>] = []
        for (t, s) in spans.enumerated() {
            for c in s {
                if c.start > lo, c.start < hi { cuts.insert(c.start) }
                if c.end > lo, c.end < hi { cuts.insert(c.end) }
            }
            // 和 [lo, hi) 相交的窗口：这些片段自己的，和紧跟在后面那片伸进来的（窗口最多往前伸进前一片）。
            let clips = doc.tracks[t].clips
            for c in s + (s.endIndex < clips.count ? [clips[s.endIndex]] : []) where c.transition != nil {
                guard let w = doc.transitionWindow(clip: c.id)?.range, w.overlaps(lo..<hi) else { continue }
                windows.append(w)
                for x in [w.lowerBound, w.upperBound] where x > lo && x < hi { cuts.insert(x) }
            }
        }
        let points = cuts.sorted()
        let blends = merge(windows)   // 按时间排好、互不相交；段也按时间出，一趟扫过去
        var w = 0
        var cursor = spans.map(\.startIndex)
        var memo = RecipeMemo()
        var out: [RenderSegment] = []
        for (a, b) in zip(points, points.dropFirst()) {
            var covering: [Clip] = []
            for (i, s) in spans.enumerated() {
                while cursor[i] < s.endIndex, s[cursor[i]].end <= a { cursor[i] += 1 }
                if cursor[i] < s.endIndex, s[cursor[i]].start <= a { covering.append(s[cursor[i]]) }
            }
            let base = covering.first(where: \.isMedia)
            var p = a
            while p < b {
                var q = b
                if let c = base {   // 下一个源片时间的整数倍
                    let at = c.sourceIn + (p - c.start)
                    q = min(b, p + ((at / length + 1) * length - at))
                }
                let source = text(p, q, covering.map { [$0] }, doc, &memo)   // 段里每条轨道至多一个片段，盖满整段
                while w < blends.count, blends[w].upperBound <= p { w += 1 }
                out.append(RenderSegment(start: p, end: q, recipe: sha256(source), titled: covering.contains { !$0.isMedia },
                                         blended: w < blends.count && blends[w].lowerBound < q))
                p = q
            }
        }
        return out
    }

    /// 和 [lo, hi) 相交的片段（片段按起点排好、互不重叠，所以终点也是升序）。
    static func overlapping(_ clips: [Clip], _ lo: Ticks, _ hi: Ticks) -> ArraySlice<Clip> {
        let first = partition(clips) { $0.end > lo }
        let last = partition(clips) { $0.start >= hi }
        return clips[first..<max(first, last)]
    }

    /// 第一个满足 `pred` 的下标（`pred` 在数组上先假后真）。
    static func partition(_ clips: [Clip], _ pred: (Clip) -> Bool) -> Int {
        var lo = 0, hi = clips.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if pred(clips[mid]) { hi = mid } else { lo = mid + 1 }
        }
        return lo
    }

    /// [p, q) 的配方原文，片段从 `doc` 的各条轨道上取。
    static func text(_ p: Ticks, _ q: Ticks, _ doc: Document, _ memo: inout RecipeMemo) -> String {
        text(p, q, doc.tracks.map { overlapping($0.clips, p, q) }, doc, &memo)
    }

    /// 每条有片段的轨道记一个「|」，轨道里每个片段：去掉排除字段的编码，截进 [p, q) 以后的入点（in）、相对 p 的起点（at）、
    /// 长度（dur）；素材片段再加素材身份。和截文档（SegmentRender 的 excerpt）一一对应：截出来的文档除了 id、音量都一样，
    /// 配方就一样。
    static func text<Clips: Collection<Clip>>(_ p: Ticks, _ q: Ticks, _ tracks: [Clips], _ doc: Document,
                                               _ memo: inout RecipeMemo) -> String {
        var s = "v\(version);len=\(q - p)"
        var titled = false
        for clips in tracks where !clips.isEmpty {
            s += ";|"
            for c in clips {
                let a = max(c.start, p), b = min(c.end, q)
                if memo.clips[c] == nil { memo.clips[c] = stripped(c, excluding: excludedClipFields, keyframes: audioOnlyKeyframes) }
                s += ";c=\(memo.clips[c]!);in=\(c.sourceIn + (a - c.start));at=\(a - p);dur=\(b - a)"
                if c.isMedia {
                    if memo.assets[c.asset] == nil { memo.assets[c.asset] = identity(doc.assets[c.asset], id: c.asset) }
                    s += ";m=\(memo.assets[c.asset]!)"
                }
                if let g = c.grade, g.amount > 0 {
                    if memo.assets[g.lut] == nil { memo.assets[g.lut] = identity(doc.assets[g.lut], id: g.lut) }
                    s += ";lut=\(memo.assets[g.lut]!)"
                }
                titled = titled || c.title != nil
            }
        }
        if titled {
            s += ";art=\(TitleArt.version);os=\(ProcessInfo.processInfo.operatingSystemVersion.majorVersion)"
        }
        return s
    }

    /// 素材身份：整条登记去掉 id、路径、书签、修改时间（大小、三段指纹、媒体信息，以后加的字段也在）。
    static func identity(_ asset: Asset?, id: String) -> String {
        guard let asset else { return "unregistered:\(id)" }
        return stripped(asset, excluding: excludedAssetFields)
    }

    /// 内核规范编码（CanonicalJSON）后去掉 `excluding` 里的顶层字段、关键帧里 `keyframes` 里的属性，键排序重编。
    static func stripped(_ value: some Encodable, excluding: Set<String>, keyframes: Set<String> = []) -> String {
        guard let data = try? CanonicalJSON.encode(value),
              var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return "?" }
        for k in excluding { object[k] = nil }
        if var keys = object["keys"] as? [String: Any] {
            for k in keyframes { keys[k] = nil }
            object["keys"] = keys.isEmpty ? nil : keys
        }
        guard let out = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return "?" }
        return String(decoding: out, as: UTF8.self)
    }

    static func sha256(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: 增量

    /// 一次提交：它的差异，和它牵动的转场窗口怎么来（跟着 EngineChange 来）。
    public struct Commit: Sendable {
        public enum Reach: Sendable {
            /// 这次提交自己的窗口（EngineChange.windows）。
            case windows(TransitionReach)
            /// 变更流里几条并成了一条、没有窗口：按并过的那条的 range 失效（时间是这次提交之后的；nil 是整条）。
            /// 挂在并进去的最后一次提交上。
            case range(Range<Ticks>?)
            /// 并进了后面一次提交的 range 里。
            case merged
        }
        public let diff: Diff
        public let reach: Reach

        public init(diff: Diff, reach: Reach) {
            self.diff = diff
            self.reach = reach
        }
    }

    /// 文档按 `diff` 改过之后（`doc` 是改后的文档），只重算动过的地方。差异牵动不到转场时用（快测）。
    public mutating func update(_ diff: Diff, in doc: Document) {
        update([Commit(diff: diff, reach: .windows(.empty))], in: doc)
    }

    /// 文档按这几次提交（按先后）改过之后（`doc` 是改后的文档），只重算动过的地方。
    public mutating func update(_ commits: [Commit], in doc: Document) {
        var dirty: [Range<Ticks>] = []
        let removed = commits.flatMap { Self.flatten($0.diff) }.flatMap(\.removed)
        for commit in commits {
            if case .windows(let w) = commit.reach { dirty.append(w.before) }   // 改前的时间，跟着下面的平移换算
            for step in Self.flatten(commit.diff) { mark(step, &dirty, removed: removed, in: doc) }
            switch commit.reach {
            case .windows(let w): dirty.append(w.after)
            case .range(let r): dirty.append(r ?? 0..<Ticks.max)
            case .merged: break
            }
        }
        reconcile(dirty, doc)
    }

    /// 一步差异动过的地方记进 `dirty`（之前记的跟着这一步的平移换算）；平移后面只有被平移的轨道时，后面的段直接挪。
    private mutating func mark(_ step: Diff, _ dirty: inout [Range<Ticks>], removed: [Placed], in doc: Document) {
        for r in step.removed { dirty.append(r.clip.start..<r.clip.end + 1) }
        // 同一步里起点、挪动量相同的平移（波纹删除作用于全部轨道时每条轨道一条）一起算。
        var groups: [(sh: Shift, tracks: Set<String>)] = []
        for s in step.shifts {
            if let i = groups.firstIndex(where: { $0.sh.from == s.from && $0.sh.by == s.by }) {
                groups[i].tracks.insert(s.track)
            } else {
                groups.append((s, [s.track]))
            }
        }
        for (sh, moving) in groups {
            let lo = min(sh.from, sh.from + sh.by), hi = max(sh.from, sh.from + sh.by)
            dirty = dirty.map { Self.moved($0, sh) }
            let others = max(doc.tracks.filter { !moving.contains($0.id) }.map(\.end).max() ?? 0,
                             removed.filter { !moving.contains($0.track) }.map(\.clip.end).max() ?? 0)
            // 被平移的轨道上有片段跨在平移点上没动（内核的命令不会这样，差异格式允许）：不能整体挪，也从平移点重算到尾。
            // （挪过的片段起点不早于 from + by，早于它又跨过 from 的一定没动。）
            let straddled = moving.contains { id in
                doc.track(id).flatMap { Self.overlapping($0.clips, sh.from, sh.from + 1).first }
                    .map { $0.start < min(sh.from, sh.from + sh.by) } ?? false
            }
            if others > lo || straddled {
                dirty.append(lo..<Ticks.max)
                continue
            }
            // 平移点之后只有被平移的轨道：后面的段整体挪，跨在平移点上的那段重算。
            for i in segments.indices where segments[i].end > sh.from {
                let s = segments[i]
                if s.start >= sh.from {
                    segments[i] = RenderSegment(start: s.start + sh.by, end: s.end + sh.by, recipe: s.recipe, titled: s.titled,
                                                blended: s.blended)
                } else {
                    dirty.append(s.start..<s.end + 1)
                }
            }
            dirty.append(lo..<hi + 1)
        }
        for a in step.added { dirty.append(a.clip.start..<a.clip.end + 1) }
        // 素材换了文件（relink_asset；或同一个 id 去掉又登记）：用它的片段（套它当 LUT 的也算）都要重算。
        let relinked = Set(step.addedAssets.map(\.id)).intersection(step.removedAssets.map(\.id))
            .union(step.relinked.map(\.new.id))
        if !relinked.isEmpty {
            for t in doc.tracks {
                for c in t.clips {
                    var uses = false
                    c.forEachAsset { uses = uses || relinked.contains($0) }
                    if uses { dirty.append(c.start..<c.end + 1) }
                }
            }
        }
    }

    static func flatten(_ d: Diff) -> [Diff] { d.group.isEmpty ? [d] : d.group.flatMap(flatten) }

    /// 平移之前记下的脏范围，换到平移之后的位置（跨在平移点上的取并）。
    static func moved(_ r: Range<Ticks>, _ sh: Shift) -> Range<Ticks> {
        let up = r.upperBound == .max ? Ticks.max : r.upperBound + sh.by
        if r.lowerBound >= sh.from { return (r.lowerBound + sh.by)..<up }
        if r.upperBound > sh.from { return r.lowerBound..<max(r.upperBound, up) }
        return r
    }

    private mutating func reconcile(_ dirty: [Range<Ticks>], _ doc: Document) {
        let end = doc.timelineEnd
        let marks = Self.merge(dirty + [end..<Ticks.max])
        let kept = segments.filter { s in !Self.intersects(marks, s.start..<s.end) }
        // 空出来的地方连同左右邻段，扩到最近的片段起止，重切。
        var regions: [Range<Ticks>] = []
        var cursor: Ticks = 0
        for (j, s) in kept.enumerated() {
            if s.start > cursor {
                regions.append(Self.region(doc, from: j > 0 ? kept[j - 1].start : cursor, to: s.end, end: end))
            } else if s.start < cursor {
                return rebuild(doc)
            }
            cursor = s.end
        }
        if cursor < end { regions.append(Self.region(doc, from: kept.last?.start ?? 0, to: end, end: end)) }
        let merged = Self.merge(regions)
        var out: [RenderSegment] = []
        var count = 0
        var r = 0
        for s in kept {
            while r < merged.count, merged[r].upperBound <= s.start {
                let built = Self.build(doc, from: merged[r].lowerBound, to: merged[r].upperBound, length: length)
                count += built.count
                out += built
                r += 1
            }
            if r < merged.count, merged[r].lowerBound < s.end { continue }
            out.append(s)
        }
        for m in merged[r...] {
            let built = Self.build(doc, from: m.lowerBound, to: m.upperBound, length: length)
            count += built.count
            out += built
        }
        guard Self.contiguous(out, end: end) else { return rebuild(doc) }
        segments = out
        recomputed = count
    }

    private mutating func rebuild(_ doc: Document) {
        segments = Self.build(doc, from: 0, to: doc.timelineEnd, length: length)
        recomputed = segments.count
        fullRebuilds += 1
    }

    static func region(_ doc: Document, from a: Ticks, to b: Ticks, end: Ticks) -> Range<Ticks> {
        let lo = edge(doc, atOrBefore: a)
        return lo..<max(lo, min(end, edge(doc, atOrAfter: b, end: end)))
    }

    /// 不晚于 p 的最近片段起止（至少是 0）。
    static func edge(_ doc: Document, atOrBefore p: Ticks) -> Ticks {
        var best: Ticks = 0
        for t in doc.tracks {
            let i = partition(t.clips) { $0.start > p }
            guard i > 0 else { continue }
            let c = t.clips[i - 1]
            best = max(best, c.end <= p ? c.end : c.start)
        }
        return best
    }

    /// 不早于 p 的最近片段起止（至多是时间线末尾）。
    static func edge(_ doc: Document, atOrAfter p: Ticks, end: Ticks) -> Ticks {
        var best = max(end, p)
        for t in doc.tracks {
            let i = partition(t.clips) { $0.start >= p }
            if i < t.clips.count { best = min(best, t.clips[i].start) }
            if i > 0, t.clips[i - 1].end >= p { best = min(best, t.clips[i - 1].end) }
        }
        return best
    }

    static func merge(_ ranges: [Range<Ticks>]) -> [Range<Ticks>] {
        var out: [Range<Ticks>] = []
        for r in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) where !r.isEmpty {
            if let last = out.last, r.lowerBound <= last.upperBound {
                out[out.count - 1] = last.lowerBound..<max(last.upperBound, r.upperBound)
            } else {
                out.append(r)
            }
        }
        return out
    }

    /// `marks` 已合并、按起点排好。
    static func intersects(_ marks: [Range<Ticks>], _ r: Range<Ticks>) -> Bool {
        var lo = 0, hi = marks.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if marks[mid].upperBound <= r.lowerBound { lo = mid + 1 } else { hi = mid }
        }
        return lo < marks.count && marks[lo].lowerBound < r.upperBound
    }

    static func contiguous(_ segs: [RenderSegment], end: Ticks) -> Bool {
        var at: Ticks = 0
        for s in segs {
            guard s.start == at, s.end > s.start else { return false }
            at = s.end
        }
        return at == end
    }
}

extension Document {
    /// 最后一个片段的结束位置。
    var timelineEnd: Ticks { tracks.map(\.end).max() ?? 0 }
}
