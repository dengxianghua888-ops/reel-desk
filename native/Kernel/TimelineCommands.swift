// 裁切、波纹删除一段、加文字（附录 A 第一批里插入、分割、删除、移动之外的三条）。
import Foundation

extension Title {
    static var schema: Schema.Node {
        Schema.object([
            "text": Schema.string("文字内容"),
            "size": Schema.integer("字号：画面高 1080 时的像素数", minimum: 1, maximum: 1000),
        ], description: "标题文字")
    }
}

// MARK: - 裁切

/// 改片段的入点或出点。
/// - 入点：`by` 为正是剪掉开头，为负是往前放出素材。不波纹时片段的尾巴不动（开头跟着挪）；
///   波纹时片段的开头不动，同轨道后面的片段跟着前移或后移。
/// - 出点：`by` 为正是往后放出素材，为负是剪掉结尾。波纹时同轨道后面的片段跟着移。
/// 不波纹时不能和相邻片段重叠；出点不能超过素材时长，入点不能小于 0。
public struct TrimClip: EditCommand {
    public enum Edge: String, Codable, Sendable {
        case inPoint = "in"
        case outPoint = "out"
    }

    public static let name = "trim_clip"
    public static let action = "修剪片段"
    public static let summary = "改片段的入点或出点（by 为正向后、为负向前）；ripple 为真时同轨道后面的片段跟着移"
    public static var paramsSchema: String {
        Schema.text(Schema.object([
            "clip": Schema.string("要裁切的片段 id"),
            "edge": ["type": "string", "enum": ["in", "out"], "description": "改入点（in）还是出点（out）"],
            "by": Schema.ticks("改多少，正数向后、负数向前，不能为 0", minimum: nil),
            "ripple": Schema.boolean("同轨道后面的片段是否跟着移"),
        ]))
    }

    public var clip: String
    public var edge: Edge
    public var by: Ticks
    public var ripple: Bool

    public init(clip: String, edge: Edge, by: Ticks, ripple: Bool) {
        self.clip = clip
        self.edge = edge
        self.by = by
        self.ripple = ripple
    }

    public func apply(to doc: inout Document) throws -> Diff {
        guard by != 0 else { throw KernelError.invalid("裁切量为 0") }
        guard let (track, original) = doc.clip(clip), let t = doc.trackIndex(track) else {
            throw KernelError.invalid("片段 \(clip) 不存在")
        }
        var trimmed = original
        switch edge {
        case .inPoint:
            trimmed.sourceIn += by
            if !ripple { trimmed.start += by }
        case .outPoint:
            trimmed.sourceOut += by
        }
        try Document.validateShape(trimmed)
        try doc.validateSource(trimmed)
        let delta = trimmed.end - original.end
        var shifts: [Shift] = []
        if ripple {
            // 后面的片段都在原片段终点及以后，整体移 delta 后仍在新终点及以后，不会重叠；
            // 片段开头没动，也不会压到前一个。
            let later = doc.tracks[t].clips.count - doc.tracks[t].insertionIndex(for: original.end)
            if later > 0, delta != 0 { shifts.append(Shift(track: track, from: original.end, by: delta, count: later)) }
        } else {
            guard doc.fits(trimmed, on: t, ignoring: clip) else {
                throw KernelError.invalid("裁切后片段 \(clip) 和相邻片段重叠")
            }
        }
        let diff = Diff(removed: [Placed(track: track, clip: original)], shifts: shifts,
                        added: [Placed(track: track, clip: trimmed)])
        try doc.apply(diff)
        return diff
    }
}

// MARK: - 波纹删除一段

/// 删掉时间线上 [start, end) 这一段，后面的内容前移补上。`tracks` 为空时作用于全部轨道。
/// 跨在边界上的片段被切开：左半保留原 id；横跨整段的片段右半要新 id，取 `newID.轨道 id`。
public struct RippleDelete: EditCommand {
    public static let name = "ripple_delete"
    public static let action = "波纹删除"
    public static let summary = "删掉时间线上 [start, end) 这一段，后面的内容前移补上；tracks 为空时作用于全部轨道"
    public static var paramsSchema: String {
        Schema.text(Schema.object([
            "start": Schema.ticks("这一段的起点"),
            "end": Schema.ticks("这一段的终点（不含），大于起点"),
            "tracks": ["type": "array", "items": ["type": "string"], "uniqueItems": true,
                       "description": "作用于哪些轨道；空数组表示全部轨道"],
            "newID": Schema.string("横跨整段的片段被切成两半时，右半的 id 取「newID.轨道 id」"),
        ]))
    }

    public var start: Ticks
    public var end: Ticks
    public var tracks: [String]
    public var newID: String

    public init(start: Ticks, end: Ticks, tracks: [String] = [], newID: String) {
        self.start = start
        self.end = end
        self.tracks = tracks
        self.newID = newID
    }

    public func apply(to doc: inout Document) throws -> Diff {
        guard start >= 0, end > start else { throw KernelError.invalid("这一段的起止不合法") }
        guard !newID.isEmpty else { throw KernelError.invalid("newID 为空") }
        guard Set(tracks).count == tracks.count else { throw KernelError.invalid("轨道重复") }
        let ids = tracks.isEmpty ? doc.tracks.map(\.id) : tracks
        let length = end - start
        var diff = Diff()
        // 先全部算好、查好，再动文档：失败时文档不变。只看和这一段相交的片段（二分找起点），
        // 不扫整条轨道。
        for id in ids {
            guard let t = doc.trackIndex(id) else { throw KernelError.invalid("轨道 \(id) 不存在") }
            let clips = doc.tracks[t].clips
            var first = doc.tracks[t].insertionIndex(for: start)
            if first > 0, clips[first - 1].end > start { first -= 1 }
            for c in clips[first...].prefix(while: { $0.start < end }) {
                diff.removed.append(Placed(track: id, clip: c))
                if c.start < start {
                    var left = c
                    left.sourceOut = c.sourceIn + (start - c.start)
                    diff.added.append(Placed(track: id, clip: left))
                }
                if c.end > end {
                    var right = c
                    right.id = c.start < start ? "\(newID).\(id)" : c.id
                    // 横跨整段被切成两半的，开头的转场留在左半。
                    if right.id != c.id { right.transition = nil }
                    right.sourceIn = c.sourceIn + (end - c.start)
                    right.start = start
                    if right.id != c.id, doc.clip(right.id) != nil {
                        throw KernelError.invalid("新片段 id \(right.id) 已存在")
                    }
                    diff.added.append(Placed(track: id, clip: right))
                }
            }
            let later = clips.count - doc.tracks[t].insertionIndex(for: end)
            if later > 0 { diff.shifts.append(Shift(track: id, from: end, by: -length, count: later)) }
        }
        guard !diff.removed.isEmpty || !diff.shifts.isEmpty else {
            throw KernelError.invalid("这一段和它后面都没有片段，没有可删的")
        }
        // 拿走跨段的片段（同一轨道一趟挪位）、前移后面的、放上切剩的两半。
        try doc.apply(diff)
        return diff
    }
}

// MARK: - 加文字

/// 在文字轨道上加一段标题。轨道不存在就新建（排在最后）。位置（文字中心）放进片段的 transform.x、y；
/// 不给就是正中（500、500，以前界面加字写死的位置）。解码时就补上，日志里的参数总是写明位置，渲染不用另给默认。
public struct AddText: EditCommand {
    public static let name = "add_text"
    public static let action = "添加文字"
    public static let summary = "加一段标题文字：内容、起止时间、位置、字号；轨道不存在就新建在最后"
    public static let defaultPosition = (x: 500, y: 500)
    public static var paramsSchema: String {
        let position = ClipProperty.x.range
        return Schema.text(Schema.object([
            "track": Schema.string("文字轨道 id"),
            "id": Schema.string("文字片段 id，工程里唯一"),
            "start": Schema.ticks("出现的时间"),
            "end": Schema.ticks("消失的时间（不含），大于出现的时间"),
            "title": Title.schema,
            "x": Schema.integer("文字中心的横向位置，千分之一画宽（0 最左，1000 最右，可以出画）；不给是 500",
                                minimum: Int64(position.lowerBound), maximum: Int64(position.upperBound)),
            "y": Schema.integer("文字中心的纵向位置，千分之一画高（0 最上，1000 最下，可以出画）；不给是 500",
                                minimum: Int64(position.lowerBound), maximum: Int64(position.upperBound)),
        ], required: ["track", "id", "start", "end", "title"]))
    }

    public var track: String
    public var id: String
    public var start: Ticks
    public var end: Ticks
    public var title: Title
    public var x: Int
    public var y: Int

    public init(track: String, id: String, start: Ticks, end: Ticks, title: Title,
                x: Int = AddText.defaultPosition.x, y: Int = AddText.defaultPosition.y) {
        self.track = track
        self.id = id
        self.start = start
        self.end = end
        self.title = title
        self.x = x
        self.y = y
    }

    enum CodingKeys: String, CodingKey { case track, id, start, end, title, x, y }
    private enum LegacyTitleKeys: String, CodingKey { case x, y }

    /// 位置先看 x、y；clip-v4 及以前的参数（和老写法）在 title.x、y 里；都没有就是默认位置。
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        track = try c.decode(String.self, forKey: .track)
        id = try c.decode(String.self, forKey: .id)
        start = try c.decode(Ticks.self, forKey: .start)
        end = try c.decode(Ticks.self, forKey: .end)
        title = try c.decode(Title.self, forKey: .title)
        let legacy = try c.nestedContainer(keyedBy: LegacyTitleKeys.self, forKey: .title)
        x = try c.decodeIfPresent(Int.self, forKey: .x) ?? legacy.decodeIfPresent(Int.self, forKey: .x)
            ?? Self.defaultPosition.x
        y = try c.decodeIfPresent(Int.self, forKey: .y) ?? legacy.decodeIfPresent(Int.self, forKey: .y)
            ?? Self.defaultPosition.y
    }

    public func apply(to doc: inout Document) throws -> Diff {
        guard end > start else { throw KernelError.invalid("文字 \(id) 的起止不合法") }
        let clip = Clip(id: id, asset: "", sourceIn: 0, sourceOut: end - start, start: start, title: title,
                        transform: Transform(x: x, y: y))
        return try InsertClip(track: track, clip: clip).apply(to: &doc)
    }
}

// MARK: - 改文字

/// 改一段标题的文字，和 `add_text` 配对；位置、字号、起止都不变，一步撤销。只能改标题片段；
/// 文字和原来一样时报不合法（没有改动，不进日志）。
public struct EditText: EditCommand {
    public static let name = "edit_text"
    public static let action = "修改文字"
    public static let summary = "改一段标题的文字内容；位置、字号、起止不变。只能改标题片段，文字和原来一样时报错"
    public static var paramsSchema: String {
        Schema.text(Schema.object([
            "clip": Schema.string("标题片段 id"),
            "text": Schema.string("新的文字"),
        ]))
    }

    public var clip: String
    public var text: String

    public init(clip: String, text: String) {
        self.clip = clip
        self.text = text
    }

    public func apply(to doc: inout Document) throws -> Diff {
        guard let (track, original) = doc.clip(clip) else { throw KernelError.invalid("片段 \(clip) 不存在") }
        guard var title = original.title else { throw KernelError.invalid("片段 \(clip) 不是标题，只能改标题的文字") }
        guard title.text != text else { throw KernelError.invalid("标题 \(clip) 的文字和原来一样，没有改动") }
        title.text = text
        var edited = original
        edited.title = title
        // 拿走原来的、放上改过的；文字为空等不合法的标题在放上时报错（Document.validateShape）。
        let diff = Diff(removed: [Placed(track: track, clip: original)], added: [Placed(track: track, clip: edited)])
        try doc.apply(diff)
        return diff
    }
}
