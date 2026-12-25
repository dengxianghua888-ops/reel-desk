// 片段命令：插入、分割、删除、移动。每条命令先校验、算出差异，再交给 `Document.apply` 一次套上：
// 失败时文档不变。
import Foundation

extension Clip {
    /// 参数里的片段。
    static var schema: Schema.Node {
        Schema.object([
            "id": Schema.string("片段 id，工程里唯一"),
            "asset": Schema.string("素材 id，要已登记；文字片段为空串", minLength: 0),
            "in": Schema.ticks("素材入点"),
            "out": Schema.ticks("素材出点（不含），大于入点"),
            "start": Schema.ticks("放在时间线上的位置"),
            "title": Title.schema,
        ], required: ["id", "asset", "in", "out", "start"],
           description: "时间线上的一个片段：素材的 [in, out) 放在 start 处；文字片段 asset 为空串、带 title")
    }
}

// MARK: - 插入

/// 把一个片段放到轨道上。轨道不存在就新建（排在最后）。画布还空着、这是第一个带画面的片段时，同一个差异里
/// 顺带定画布（Canvas.swift）。
public struct InsertClip: EditCommand {
    public static let name = "insert_clip"
    public static let action = "放入片段"
    public static let summary = "把一个片段放到轨道上；轨道不存在就新建在最后；不能和轨道上已有片段重叠"
    public static var paramsSchema: String {
        Schema.text(Schema.object(["track": Schema.string("轨道 id"), "clip": Clip.schema]))
    }

    public var track: String
    public var clip: Clip

    public init(track: String, clip: Clip) {
        self.track = track
        self.clip = clip
    }

    public func apply(to doc: inout Document) throws -> Diff {
        try Document.validateShape(clip)
        try doc.validateSource(clip)
        guard doc.clip(clip.id) == nil else { throw KernelError.invalid("片段 \(clip.id) 已存在") }
        var created: String?
        if let t = doc.trackIndex(track) {
            guard doc.fits(clip, on: t) else { throw KernelError.invalid("片段 \(clip.id) 和轨道 \(track) 上的片段重叠") }
        } else {
            guard !track.isEmpty else { throw KernelError.invalid("轨道 id 为空") }
            created = track
        }
        let diff = Diff(canvas: doc.canvasOnInsert(clip), addedTrack: created, added: [Placed(track: track, clip: clip)])
        try doc.apply(diff)
        return diff
    }
}

// MARK: - 分割

/// 在时间线位置 `at` 把片段一分为二。左半保留原 id 和开头的转场，右半用 `newID`。
public struct SplitClip: EditCommand {
    public static let name = "split_clip"
    public static let action = "分割片段"
    public static let summary = "在时间线位置 at 把片段一分为二；左半保留原 id，右半用 newID"
    public static var paramsSchema: String {
        Schema.text(Schema.object([
            "clip": Schema.string("要分割的片段 id"),
            "at": Schema.ticks("分割点在时间线上的位置，要在片段内部"),
            "newID": Schema.string("右半新片段的 id，工程里唯一"),
        ]))
    }

    public var clip: String
    public var at: Ticks
    public var newID: String

    public init(clip: String, at: Ticks, newID: String) {
        self.clip = clip
        self.at = at
        self.newID = newID
    }

    public func apply(to doc: inout Document) throws -> Diff {
        guard let (track, original) = doc.clip(clip) else { throw KernelError.invalid("片段 \(clip) 不存在") }
        guard at > original.start, at < original.end else {
            throw KernelError.invalid("分割点不在片段 \(clip) 内部")
        }
        guard !newID.isEmpty, doc.clip(newID) == nil else { throw KernelError.invalid("新片段 id \(newID) 为空或已存在") }
        var left = original
        left.sourceOut = original.sourceIn + (at - original.start)
        var right = original
        right.id = newID
        right.sourceIn = left.sourceOut
        right.start = at
        // 开头的转场留在左半；右半的开头是新切出来的，接着左半放，没有转场。
        right.transition = nil
        // 左右两半正好填满原片段的位置。
        let diff = Diff(removed: [Placed(track: track, clip: original)],
                        added: [Placed(track: track, clip: left), Placed(track: track, clip: right)])
        try doc.apply(diff)
        return diff
    }
}

// MARK: - 删除

/// 删掉一个片段。`ripple` 为真时，同轨道后面的片段一起前移补上空隙。
public struct DeleteClip: EditCommand {
    public static let name = "delete_clip"
    public static let action = "删除片段"
    public static let summary = "删掉一个片段；ripple 为真时同轨道后面的片段一起前移，补上空隙"
    public static var paramsSchema: String {
        Schema.text(Schema.object([
            "clip": Schema.string("要删的片段 id"),
            "ripple": Schema.boolean("同轨道后面的片段是否前移补上空隙"),
        ]))
    }

    public var clip: String
    public var ripple: Bool

    public init(clip: String, ripple: Bool) {
        self.clip = clip
        self.ripple = ripple
    }

    public func apply(to doc: inout Document) throws -> Diff {
        guard let (track, original) = doc.clip(clip), let t = doc.trackIndex(track) else {
            throw KernelError.invalid("片段 \(clip) 不存在")
        }
        var shifts: [Shift] = []
        if ripple {
            // 后面的片段都在原片段终点及以后，前移一个片段长正好补上，不会重叠。
            let later = doc.tracks[t].clips.count - doc.tracks[t].insertionIndex(for: original.end)
            if later > 0 { shifts.append(Shift(track: track, from: original.end, by: -original.duration, count: later)) }
        }
        let diff = Diff(removed: [Placed(track: track, clip: original)], shifts: shifts)
        try doc.apply(diff)
        return diff
    }
}

// MARK: - 移动

/// 把片段移到 `track` 轨道的 `start` 位置（轨道要已存在），不能和别的片段重叠。
public struct MoveClip: EditCommand {
    public static let name = "move_clip"
    public static let action = "移动片段"
    public static let summary = "把片段移到某条已有轨道的某个位置；不能和别的片段重叠"
    public static var paramsSchema: String {
        Schema.text(Schema.object([
            "clip": Schema.string("要移动的片段 id"),
            "track": Schema.string("目标轨道 id，要已存在"),
            "start": Schema.ticks("新位置"),
        ]))
    }

    public var clip: String
    public var track: String
    public var start: Ticks

    public init(clip: String, track: String, start: Ticks) {
        self.clip = clip
        self.track = track
        self.start = start
    }

    public func apply(to doc: inout Document) throws -> Diff {
        guard let (from, original) = doc.clip(clip) else { throw KernelError.invalid("片段 \(clip) 不存在") }
        guard let t = doc.trackIndex(track) else { throw KernelError.invalid("轨道 \(track) 不存在") }
        guard start >= 0 else { throw KernelError.invalid("位置为负") }
        var moved = original
        moved.start = start
        guard doc.fits(moved, on: t, ignoring: clip) else {
            throw KernelError.invalid("移到 \(track) 后和别的片段重叠")
        }
        let diff = Diff(removed: [Placed(track: from, clip: original)], added: [Placed(track: track, clip: moved)])
        try doc.apply(diff)
        return diff
    }
}
