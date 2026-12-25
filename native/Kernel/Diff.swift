// 文档差异：一条命令拿走了哪些片段、平移了哪一截、放上了哪些片段，新建或删掉了哪条轨道，
// 登记或去掉了哪些素材。
//
// 日志里每条命令都带一份差异。重开工程时重放的是差异，不是命令：
// - 命令的实现以后会改（比如分割的取整规则），老日志用新代码重放可能得到不同结果；差异只是
//   「拿走 A、平移 B、放上 C」，和命令实现的版本无关。
// - 重放时会核对「拿走的片段」和文档里的现状完全一致、「平移」涉及的片段数对得上，对不上就报库
//   损坏，不会悄悄剪错。
// - 反过来套用（`inverted()`）就是撤销，不用重算整份文档。
// - 波纹删除后面的片段整体前移，记成一条「平移」，不逐个列出：差异大小不随时间线长度涨。
// - 采用一条建议（`adopt_draft`）的差异是成组的：各步差异按顺序放在 `group` 里，反向就是倒序逐个反向
//   （clip-v3）。
//
// 边界：差异是片段级的，不是通用 JSON patch。文字是带 `title` 的片段，素材登记有自己的两个字段
// （clip-v2），给素材换文件（relink_asset）有自己的一个字段（clip-v4），改画布有自己的一个字段（clip-v5）。
// 效果和关键帧是片段的字段，改效果就是拿走、放上片段，不另加字段（clip-v5）；调色和转场也是（clip-v6）。
// 以后文档加了片段以外的东西，要给差异加对应的字段，并在 meta 的 diff_format 里换版本号；来不及加的那类命令可以先退回「重放命令本身」，
// 代价是重放结果会跟着命令实现的版本变。
import Foundation

/// 某条轨道上的某个片段。
public struct Placed: Codable, Equatable, Sendable {
    public var track: String
    public var clip: Clip

    public init(track: String, clip: Clip) {
        self.track = track
        self.clip = clip
    }

    enum CodingKeys: String, CodingKey { case track = "t", clip = "c" }
}

/// 把 `track` 上 `start >= from` 的片段整体平移 `by`。`count` 是应当涉及的片段数，用来核对。
public struct Shift: Codable, Equatable, Sendable {
    public var track: String
    public var from: Ticks
    public var by: Ticks
    public var count: Int

    public init(track: String, from: Ticks, by: Ticks, count: Int) {
        self.track = track
        self.from = from
        self.by = by
        self.count = count
    }

    enum CodingKeys: String, CodingKey { case track = "t", from = "f", by = "b", count = "n" }

    /// 平移之后这些片段都在 `from + by` 及以后，反过来移回去。
    var inverted: Shift { Shift(track: track, from: from + by, by: -by, count: count) }
}

/// 按顺序套用：改画布 → 登记素材 → 换文件 → 新建轨道 → 拿走 → 平移 → 放上 → 删轨道 → 去掉素材。
public struct Diff: Codable, Equatable, Sendable {
    /// 改画布（Canvas.swift）。
    public var canvas: CanvasChange?
    public var addedAssets: [Asset]
    /// 给素材换文件：id 和媒体属性不变，身份（路径、书签、大小、修改时间、指纹）换掉。
    public var relinked: [Relink]
    public var addedTrack: String?
    public var removed: [Placed]
    public var shifts: [Shift]
    public var added: [Placed]
    public var removedTrack: String?
    public var removedAssets: [Asset]
    /// 成组的差异（采用一条建议）：按顺序套用的各步。非空时其余字段都空。
    public var group: [Diff]

    public init(canvas: CanvasChange? = nil, addedAssets: [Asset] = [], relinked: [Relink] = [], addedTrack: String? = nil, removed: [Placed] = [],
                shifts: [Shift] = [], added: [Placed] = [], removedTrack: String? = nil, removedAssets: [Asset] = [],
                group: [Diff] = []) {
        self.canvas = canvas
        self.addedAssets = addedAssets
        self.relinked = relinked
        self.addedTrack = addedTrack
        self.removed = removed
        self.shifts = shifts
        self.added = added
        self.removedTrack = removedTrack
        self.removedAssets = removedAssets
        self.group = group
    }

    /// 反向差异：套用它就撤销了这一步。
    public func inverted() -> Diff {
        guard group.isEmpty else { return Diff(group: group.reversed().map { $0.inverted() }) }
        return Diff(canvas: canvas?.inverted, addedAssets: removedAssets, relinked: relinked.reversed().map(\.inverted), addedTrack: removedTrack,
             removed: added,
             shifts: shifts.reversed().map(\.inverted), added: removed, removedTrack: addedTrack,
             removedAssets: addedAssets)
    }

    /// 把差异套到文档上（重放日志、撤销重做用）。对不上现状时抛 `.corrupt`，文档不变。
    public func apply(to doc: inout Document) throws {
        do { try doc.apply(self) } catch KernelError.invalid(let m) {
            throw KernelError.corrupt("差异套不上：\(m)")
        }
    }

    // 空的字段不写进 JSON，日志里每条差异尽量短。
    enum CodingKeys: String, CodingKey {
        case canvas = "cv", addedAssets = "aa", relinked = "rl", addedTrack = "at", removed = "r", shifts = "s", added = "a"
        case removedTrack = "rt"
        case removedAssets = "ra", group = "g"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        canvas = try c.decodeIfPresent(CanvasChange.self, forKey: .canvas)
        addedAssets = try c.decodeIfPresent([Asset].self, forKey: .addedAssets) ?? []
        relinked = try c.decodeIfPresent([Relink].self, forKey: .relinked) ?? []
        removedAssets = try c.decodeIfPresent([Asset].self, forKey: .removedAssets) ?? []
        addedTrack = try c.decodeIfPresent(String.self, forKey: .addedTrack)
        removed = try c.decodeIfPresent([Placed].self, forKey: .removed) ?? []
        shifts = try c.decodeIfPresent([Shift].self, forKey: .shifts) ?? []
        added = try c.decodeIfPresent([Placed].self, forKey: .added) ?? []
        removedTrack = try c.decodeIfPresent(String.self, forKey: .removedTrack)
        group = try c.decodeIfPresent([Diff].self, forKey: .group) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(canvas, forKey: .canvas)
        if !addedAssets.isEmpty { try c.encode(addedAssets, forKey: .addedAssets) }
        if !relinked.isEmpty { try c.encode(relinked, forKey: .relinked) }
        if !removedAssets.isEmpty { try c.encode(removedAssets, forKey: .removedAssets) }
        try c.encodeIfPresent(addedTrack, forKey: .addedTrack)
        if !removed.isEmpty { try c.encode(removed, forKey: .removed) }
        if !shifts.isEmpty { try c.encode(shifts, forKey: .shifts) }
        if !added.isEmpty { try c.encode(added, forKey: .added) }
        try c.encodeIfPresent(removedTrack, forKey: .removedTrack)
        if !group.isEmpty { try c.encode(group, forKey: .group) }
    }
}
