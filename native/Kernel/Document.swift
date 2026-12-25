// 文档模型：轨道和片段。内核只依赖标准库、Foundation、SQLite（不变量第 7 条）。
//
// 时间一律是整数 flick（1/705_600_000 秒）：23.976、24、25、29.97、30、50、59.94、60、120 帧每秒的
// 一帧都是整数个 flick，剪切点不会有浮点误差。Int64 能表示约 413 年。
import Foundation

public typealias Ticks = Int64

public enum TimeBase {
    /// 一秒等于多少 flick。
    public static let perSecond: Ticks = 705_600_000

    /// 报错、冲突说明里的时间：秒，三位小数。
    static func seconds(_ t: Ticks) -> String {
        String(format: "%.3f 秒", Double(t) / Double(perSecond))
    }
}

/// 时间线上的一个片段：引用素材 `asset` 的 [sourceIn, sourceOut)，放在时间线 `start` 处。
/// 文字片段（标题）没有素材：`asset` 为空，`title` 是文字；入出点只表示长度。
/// 效果（画面变换、音量、关键帧、蒙版、模糊）是可选字段，不写就是默认值，见 Effects.swift；调色（LUT）见
/// Grade.swift，开头的转场见 Transitions.swift。
public struct Clip: Codable, Equatable, Hashable, Sendable {
    public var id: String
    public var asset: String
    public var sourceIn: Ticks
    public var sourceOut: Ticks
    public var start: Ticks
    public var title: Title?
    /// 画面怎么摆；默认值就是升级前的摆法。标题的位置也在这里（transform.x、y）。
    public var transform: Transform
    /// 音量，千分比，0…4000（1000 原样，4000 约 +12 dB）。
    public var volume: Int
    /// 关键帧；某个属性有关键帧时，它的静态值（transform 里那一项、volume）不生效。
    public var keys: KeyframeSet
    public var mask: Mask?
    public var blur: Blur?
    /// 调色：套一个 LUT 素材。
    public var grade: Grade?
    /// 本片开头的转场（以和前片的切点为中心）。
    public var transition: Transition?

    public init(id: String, asset: String, sourceIn: Ticks, sourceOut: Ticks, start: Ticks, title: Title? = nil,
                transform: Transform = Transform(), volume: Int = 1000, keys: KeyframeSet = KeyframeSet(),
                mask: Mask? = nil, blur: Blur? = nil, grade: Grade? = nil, transition: Transition? = nil) {
        self.id = id
        self.asset = asset
        self.sourceIn = sourceIn
        self.sourceOut = sourceOut
        self.start = start
        self.title = title
        self.transform = transform
        self.volume = volume
        self.keys = keys
        self.mask = mask
        self.blur = blur
        self.grade = grade
        self.transition = transition
    }

    public var duration: Ticks { sourceOut - sourceIn }
    public var end: Ticks { start + duration }

    enum CodingKeys: String, CodingKey {
        case id, asset, sourceIn = "in", sourceOut = "out", start, title, transform, volume, keys, mask, blur, grade
        case transition
    }

    /// clip-v4 及以前标题的位置在 title.x、y 里。
    private enum LegacyTitleKeys: String, CodingKey { case x, y }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        asset = try c.decode(String.self, forKey: .asset)
        sourceIn = try c.decode(Ticks.self, forKey: .sourceIn)
        sourceOut = try c.decode(Ticks.self, forKey: .sourceOut)
        start = try c.decode(Ticks.self, forKey: .start)
        title = try c.decodeIfPresent(Title.self, forKey: .title)
        transform = try c.decodeIfPresent(Transform.self, forKey: .transform) ?? Transform()
        if title != nil, !c.contains(.transform) {
            // 旧日志、旧快照、旧草稿里的标题：读的时候把位置搬进 transform，不改写日志行（日志不可变）。
            let legacy = try c.nestedContainer(keyedBy: LegacyTitleKeys.self, forKey: .title)
            transform.x = try legacy.decodeIfPresent(Int.self, forKey: .x) ?? transform.x
            transform.y = try legacy.decodeIfPresent(Int.self, forKey: .y) ?? transform.y
        }
        volume = try c.decodeIfPresent(Int.self, forKey: .volume) ?? 1000
        keys = try c.decodeIfPresent(KeyframeSet.self, forKey: .keys) ?? KeyframeSet()
        mask = try c.decodeIfPresent(Mask.self, forKey: .mask)
        blur = try c.decodeIfPresent(Blur.self, forKey: .blur)
        grade = try c.decodeIfPresent(Grade.self, forKey: .grade)
        transition = try c.decodeIfPresent(Transition.self, forKey: .transition)
    }

    /// 默认值不写，没有效果的片段编码出来和以前一样短。
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(asset, forKey: .asset)
        try c.encode(sourceIn, forKey: .sourceIn)
        try c.encode(sourceOut, forKey: .sourceOut)
        try c.encode(start, forKey: .start)
        try c.encodeIfPresent(title, forKey: .title)
        if transform != Transform() { try c.encode(transform, forKey: .transform) }
        if volume != 1000 { try c.encode(volume, forKey: .volume) }
        if !keys.isEmpty { try c.encode(keys, forKey: .keys) }
        try c.encodeIfPresent(mask, forKey: .mask)
        try c.encodeIfPresent(blur, forKey: .blur)
        try c.encodeIfPresent(grade, forKey: .grade)
        try c.encodeIfPresent(transition, forKey: .transition)
    }
}

/// 标题文字：内容和字号。位置在片段的 transform.x、y（文字中心），怎么画归媒体线的合成器。
public struct Title: Codable, Equatable, Hashable, Sendable {
    public var text: String
    /// 字号：画面高 1080 时的像素数，别的画面高按比例缩放。
    public var size: Int

    public init(text: String, size: Int) {
        self.text = text
        self.size = size
    }
}

/// 一条轨道。`clips` 按 `start` 升序，互不重叠。
public struct Track: Codable, Equatable, Sendable {
    public let id: String
    public internal(set) var clips: [Clip]
    /// 顺序键：和 `clips` 一一对应、严格递增。平移不改它，所以按 id 找片段时拿索引里记的键二分，
    /// 波纹平移不用改索引。不参与比较和编码。
    var keys: [Int64] = []

    public init(id: String, clips: [Clip] = []) {
        self.id = id
        self.clips = clips
    }

    enum CodingKeys: String, CodingKey { case id, clips }

    public static func == (a: Track, b: Track) -> Bool { a.id == b.id && a.clips == b.clips }

    /// 片段结束最晚的位置；空轨道是 0。
    public var end: Ticks { clips.last?.end ?? 0 }

    /// 第一个 `start >= t` 的片段下标（二分）。
    func insertionIndex(for t: Ticks) -> Int {
        var lo = 0, hi = clips.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if clips[mid].start < t { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }
}

/// 整份文档。只能经由命令（`EditCommand`）或日志里的差异（`Diff`）修改；修改都走 `apply(_ diff:)`
/// （见 DocumentEdit.swift），失败时文档不变。
public struct Document: Sendable {
    public internal(set) var tracks: [Track] = []
    /// 登记过的素材，按 id。
    public internal(set) var assets: [String: Asset] = [:]
    /// 画布（成片宽高和帧率）；老工程和还没定画布的为 nil，渲染用 `renderCanvas`（Canvas.swift）。
    public internal(set) var canvas: Canvas?
    /// 片段 id → 所在轨道 id 和顺序键：按键在轨道里二分就找到它，找片段不随片段数变慢。
    /// 不参与比较和编码，解码时重建。
    var slots: [String: Slot] = [:]
    /// 素材 id → 引用它的素材片段数。去掉登记时查它，不用扫全部片段。
    var uses: [String: Int] = [:]
    /// 素材 id 按 `<` 升序，和 `assets` 的键一一对应：按 id 分页（`assetIDs(after:limit:)`）时二分找起点。
    /// 只在登记、去掉素材（和它们的撤回）时改，换文件不动。不参与比较和编码，解码时重建。
    var assetOrder: [String] = []

    struct Slot: Sendable {
        var track: String
        var key: Int64
    }

    public init() {}

    public var clipCount: Int { slots.count }

    /// 比 `after` 大的素材 id，按 `<` 升序，最多 `limit` 个。按页读素材（Agent 的 read_assets）用：二分找起点，
    /// 花费跟 `limit` 走，不扫素材表。要知道还有没有下一页，多取一个。
    public func assetIDs(after: String = "", limit: Int) -> ArraySlice<String> {
        let from = Self.upperBound(assetOrder, after)
        return assetOrder[from..<from + min(max(limit, 0), assetOrder.count - from)]
    }

    /// 有片段在用这个素材（片段自己的素材，或套的 LUT）。查引用计数，不扫片段。
    public func isUsed(_ asset: String) -> Bool { uses[asset, default: 0] > 0 }

    /// 升序数组里第一个比 `x` 大的下标。
    static func upperBound(_ a: [String], _ x: String) -> Int {
        var lo = 0, hi = a.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if a[mid] <= x { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    public func track(_ id: String) -> Track? {
        tracks.first { $0.id == id }
    }

    /// 找片段，返回它所在的轨道 id 和片段本身。
    public func clip(_ id: String) -> (track: String, clip: Clip)? {
        guard let (t, i) = position(of: id) else { return nil }
        return (tracks[t].id, tracks[t].clips[i])
    }

    /// 片段在第几条轨道的第几个：按顺序键二分。
    func position(of id: String) -> (track: Int, index: Int)? {
        guard let slot = slots[id], let t = trackIndex(slot.track) else { return nil }
        let keys = tracks[t].keys
        var lo = 0, hi = keys.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if keys[mid] < slot.key { lo = mid + 1 } else { hi = mid }
        }
        guard lo < keys.count, keys[lo] == slot.key, tracks[t].clips[lo].id == id else { return nil }
        return (t, lo)
    }

    func trackIndex(_ id: String) -> Int? {
        tracks.firstIndex { $0.id == id }
    }

    /// 片段放到 `track` 的 [start, start+duration) 会不会和别的片段重叠（忽略 `ignoring` 这个 id）。
    func fits(_ clip: Clip, on trackIndex: Int, ignoring: String? = nil) -> Bool {
        let clips = tracks[trackIndex].clips
        let i = tracks[trackIndex].insertionIndex(for: clip.start)
        // 只需看插入点两侧最近的、不是自己的片段。
        var j = i - 1
        while j >= 0, clips[j].id == ignoring { j -= 1 }
        if j >= 0, clips[j].end > clip.start { return false }
        var k = i
        while k < clips.count, clips[k].id == ignoring { k += 1 }
        if k < clips.count, clips[k].start < clip.end { return false }
        return true
    }

    static func validateShape(_ clip: Clip) throws {
        guard !clip.id.isEmpty else { throw KernelError.invalid("片段 id 为空") }
        guard clip.sourceIn >= 0, clip.sourceOut > clip.sourceIn else {
            throw KernelError.invalid("片段 \(clip.id) 的入出点不合法")
        }
        guard clip.start >= 0 else { throw KernelError.invalid("片段 \(clip.id) 的位置为负") }
        guard clip.start <= Ticks.max - clip.duration else { throw KernelError.invalid("片段 \(clip.id) 的终点超出范围") }
        if let title = clip.title {
            guard clip.asset.isEmpty else { throw KernelError.invalid("文字片段 \(clip.id) 不能带素材") }
            guard !title.text.isEmpty, (1...1000).contains(title.size) else {
                throw KernelError.invalid("文字片段 \(clip.id) 的文字或字号不合法")
            }
        } else if clip.asset.isEmpty {
            throw KernelError.invalid("片段 \(clip.id) 没有素材")
        }
        try clip.validateEffects()
        try clip.validateGradeAndTransition()
    }

    /// 素材片段引用的素材必须先登记（`import_asset`），出点不能超过素材时长（静态图不限）；LUT 素材不能放上时间线，
    /// 套的 LUT 要是登记过的 LUT 素材。
    func validateSource(_ clip: Clip) throws {
        try validateLUT(of: clip)
        guard clip.title == nil else { return }
        guard let asset = assets[clip.asset] else {
            throw KernelError.invalid("片段 \(clip.id) 引用的素材 \(clip.asset) 没登记，先 import_asset")
        }
        guard asset.media.lut == nil else {
            throw KernelError.invalid("素材 \(clip.asset) 是 LUT，不能放上时间线；用 set_lut 套到片段上")
        }
        guard asset.media.still || clip.sourceOut <= asset.media.duration else {
            throw KernelError.invalid("片段 \(clip.id) 的出点超过素材 \(clip.asset) 的时长")
        }
    }
}

extension Document {
    /// 一份不和这份共用存储的深拷贝，耗时随片段数线性涨。给要拿着某一刻的文档跑很久的地方用：导出、后台渲染。
    ///
    /// 文档是值类型，`engine.document()` 拿到的副本和内核那份共用存储（写时复制）：副本还拿在手里时，内核下一次
    /// 编辑就要先把整份复制一遍，耗时随片段数涨（不变量第 1 条）。用法：拿到快照，马上在自己的后台任务里调这个，
    /// 再放掉快照，只拿着返回的这份。复制的代价由调用方在后台出，内核那份又是独占的。
    /// 要一份独立的文档只用这个，不用编码再解码（第 8 条）。
    public func detached() -> Document {
        // map、mapValues 都新开存储；片段、素材里的字符串和小字典照旧共用，内核改到哪个才复制哪个，代价和片段数无关。
        var copy = Document()
        copy.tracks = tracks.map { t in
            var fresh = Track(id: t.id, clips: t.clips.map { $0 })
            fresh.keys = t.keys.map { $0 }
            return fresh
        }
        copy.assets = assets.mapValues { $0 }
        copy.canvas = canvas
        copy.slots = slots.mapValues { $0 }
        copy.uses = uses.mapValues { $0 }
        copy.assetOrder = assetOrder.map { $0 }
        return copy
    }
}

extension Document: Equatable {
    public static func == (a: Document, b: Document) -> Bool {
        a.tracks == b.tracks && a.assets == b.assets && a.canvas == b.canvas
    }
}

extension Document: Codable {
    enum CodingKeys: String, CodingKey { case tracks, assets, canvas }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let tracks = try c.decode([Track].self, forKey: .tracks)
        let assets = try c.decodeIfPresent([String: Asset].self, forKey: .assets) ?? [:]
        // 重新走一遍登记和放片段，顺带校验快照本身没有重叠、重复 id、超出素材时长的片段。
        var doc = Document()
        if let canvas = try c.decodeIfPresent(Canvas.self, forKey: .canvas) {
            try doc.apply(Diff(canvas: CanvasChange(old: nil, new: canvas)))
        }
        for (id, asset) in assets.sorted(by: { $0.key < $1.key }) {
            guard id == asset.id else { throw KernelError.invalid("素材表的键 \(id) 和素材 id 不一致") }
            try doc.apply(Diff(addedAssets: [asset]))
        }
        for t in tracks {
            try doc.apply(Diff(addedTrack: t.id, added: t.clips.map { Placed(track: t.id, clip: $0) }))
        }
        self = doc
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(tracks, forKey: .tracks)
        if !assets.isEmpty { try c.encode(assets, forKey: .assets) }
        try c.encodeIfPresent(canvas, forKey: .canvas)
    }
}
