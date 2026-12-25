// 转场：叠化、闪黑、擦除。挂在切点后面那个片段（本片）的 `transition` 上，记种类和时长 d。
//
// 实际作用在哪一段只在这里算（`Document.transitionWindow`），媒体合成、界面、Agent 都调它（不变量第 8 条）：
// - 同轨紧挨着的前片（前片终点 == 本片起点）：以切点为中心，前 d/2 落在前片尾上、后一半落在本片头上。前片在出点后
//   多放，本片在入点前提前放；素材有余量用余量，不够就停在尾帧、首帧，窗口里分别标出哪边停帧。
// - 没有紧挨着的前片：淡入，从下面的轨道（或黑）过渡进来，窗口是本片的头 d。
// 时间线长度、片段位置都不变；改转场就是拿走、放上本片，差异不加字段，撤销、重放、草稿冲突都是现成的。
//
// set_transition 在设的时候把关：短于一帧、比前片或本片长、和相邻切点上的转场窗口重叠，都报错。之后的剪辑（裁短、
// 删掉前片、挪开）不因为转场报错，转场也不删：前片没了就变淡入；比前片或本片长了窗口为 nil、不生效，剪回去又生效。
//
// 以切点为中心的两个窗口不会重叠：d 不超过两边片段的长度，所以伸进中间那片的 d1/2 + d2/2 不超过它的长度。会重叠的
// 只有之后的剪辑让淡入撞上下一个切点的窗口：涉及本片和下一片两段，加上下面那层，A/B 两条合成轨够用。
//
// 变更流的时间段（ChangeFeed.swift 的 `Document.changeRange(after:)`）并上牵动的转场窗口，改前、改后各算一次。
import Foundation

public struct Transition: Codable, Equatable, Hashable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        /// 叠化：前片渐隐、本片渐显。
        case dissolve
        /// 闪黑：前一半前片暗到黑，后一半从黑亮到本片。
        case dipToBlack = "dip_to_black"
        /// 擦除：一条硬边扫过画面，扫过的地方换成本片。方向是边移动的方向，wipe_left 是从右往左扫。
        case wipeLeft = "wipe_left", wipeRight = "wipe_right", wipeUp = "wipe_up", wipeDown = "wipe_down"
    }

    public var kind: Kind
    /// 时长，flick。
    public var duration: Ticks

    public init(kind: Kind, duration: Ticks) {
        self.kind = kind
        self.duration = duration
    }
}

/// 一个片段开头的转场实际作用的一段。
public struct TransitionWindow: Equatable, Sendable {
    /// 时间线时间，左闭右开。
    public var range: Range<Ticks>
    /// 同轨紧挨着的前片；nil 是淡入（从下面的轨道或黑过渡进来，区间从本片起点开始）。
    public var previous: Clip?
    /// 前片的素材在出点之后不够放到区间结束，停在尾帧。标题、静态图没有时间，不算停帧。
    public var previousHolds: Bool
    /// 本片的素材在入点之前不够从区间开始放，停在首帧。
    public var clipHolds: Bool

    public init(range: Range<Ticks>, previous: Clip?, previousHolds: Bool, clipHolds: Bool) {
        self.range = range
        self.previous = previous
        self.previousHolds = previousHolds
        self.clipHolds = clipHolds
    }
}

extension Document {
    /// 片段开头的转场作用在哪一段。没有转场、片段不存在，或者之后的剪辑让它放不下了（比前片或本片长）时为 nil。
    /// 按 id 二分找片段，耗时和片段数无关。
    public func transitionWindow(clip id: String) -> TransitionWindow? {
        guard let (t, i) = position(of: id) else { return nil }
        return window(track: t, index: i)
    }

    /// 第 t 条轨道第 i 个片段开头的转场窗口；没有转场或放不下为 nil。
    func window(track t: Int, index i: Int) -> TransitionWindow? {
        guard let transition = tracks[t].clips[i].transition else { return nil }
        return try? fit(transition, track: t, index: i).get()
    }

    /// `transition` 放在第 t 条轨道第 i 个片段开头时的窗口；放不下时是原因。
    func fit(_ transition: Transition, track t: Int, index i: Int) -> Result<TransitionWindow, KernelError> {
        let clips = tracks[t].clips, clip = clips[i], d = transition.duration
        guard d <= clip.duration else {
            return .failure(.invalid("转场 \(TimeBase.seconds(d)) 比片段 \(clip.id)（\(TimeBase.seconds(clip.duration))）长"))
        }
        guard i > 0, clips[i - 1].end == clip.start else {
            return .success(TransitionWindow(range: clip.start..<clip.start + d, previous: nil, previousHolds: false,
                                             clipHolds: false))
        }
        let previous = clips[i - 1]
        guard d <= previous.duration else {
            return .failure(.invalid("转场 \(TimeBase.seconds(d)) 比前面紧挨着的片段 \(previous.id)"
                                     + "（\(TimeBase.seconds(previous.duration))）长"))
        }
        let lead = d / 2, from = clip.start - lead
        return .success(TransitionWindow(range: from..<from + d, previous: previous,
                                         previousHolds: !hasFootage(previous, from: previous.sourceOut, length: d - lead),
                                         clipHolds: !hasFootage(clip, from: clip.sourceIn - lead, length: lead)))
    }

    /// 片段的素材在素材时间 [from, from + length) 上都有画面。标题、静态图没有时间，总是有。
    private func hasFootage(_ c: Clip, from: Ticks, length: Ticks) -> Bool {
        guard c.title == nil, let media = assets[c.asset]?.media, !media.still else { return true }
        return from >= 0 && length <= media.duration - from
    }

    /// set_transition 的把关：至少一帧；不比前片、本片长；不和相邻切点上的转场窗口重叠。
    func checkTransition(_ transition: Transition, on id: String) throws {
        guard let (t, i) = position(of: id) else { throw KernelError.invalid("片段 \(id) 不存在") }
        let frame = (renderCanvas?.frameDuration ?? FrameDuration(value: 1, timescale: 30)).ticks
        guard transition.duration >= frame else {
            throw KernelError.invalid("转场至少一帧（\(TimeBase.seconds(frame))），给的是 \(TimeBase.seconds(transition.duration))")
        }
        let window = try fit(transition, track: t, index: i).get()
        let clips = tracks[t].clips
        if i > 0, let before = self.window(track: t, index: i - 1), before.range.upperBound > window.range.lowerBound {
            throw KernelError.invalid("和片段 \(clips[i - 1].id) 开头的转场重叠：那个转场到 "
                                      + "\(TimeBase.seconds(before.range.upperBound)) 才结束")
        }
        if i + 1 < clips.count, let after = self.window(track: t, index: i + 1),
           window.range.upperBound > after.range.lowerBound {
            throw KernelError.invalid("和片段 \(clips[i + 1].id) 开头的转场重叠：那个转场从 "
                                      + "\(TimeBase.seconds(after.range.lowerBound)) 就开始")
        }
    }
}

/// 给片段开头设转场（已有就换掉），或去掉（kind 给 none）。
public struct SetTransition: EditCommand {
    public static let name = "set_transition"
    public static let action = "设置转场"
    public static let summary = "给片段开头设转场（叠化、闪黑、擦除），以和同轨前一个片段的切点为中心；"
        + "没有紧挨着的前片是淡入；kind 给 none 是去掉"
    public static var paramsSchema: String {
        Schema.text(Schema.object([
            "clip": Schema.string("片段 id：转场挂在它开头"),
            "kind": ["type": "string", "enum": ["none"] + Transition.Kind.allCases.map(\.rawValue),
                     "description": "dissolve 叠化、dip_to_black 闪黑、wipe_left/right/up/down 擦除（边往哪边扫）；none 去掉"],
            "duration": Schema.ticks("时长：至少一帧，不超过本片和紧挨着的前片；kind 为 none 时不给", minimum: 1),
        ], required: ["clip", "kind"]))
    }

    public var clip: String
    /// nil 是去掉（参数里写 none）。
    public var kind: Transition.Kind?
    /// kind 为 none 时不用，也不编码。
    public var duration: Ticks

    public init(clip: String, kind: Transition.Kind?, duration: Ticks = 0) {
        self.clip = clip
        self.kind = kind
        self.duration = duration
    }

    enum CodingKeys: String, CodingKey { case clip, kind, duration }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        clip = try c.decode(String.self, forKey: .clip)
        let raw = try c.decode(String.self, forKey: .kind)
        if raw == "none" {
            kind = nil
        } else if let k = Transition.Kind(rawValue: raw) {
            kind = k
        } else {
            throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "不认识的转场 \(raw)")
        }
        duration = try c.decodeIfPresent(Ticks.self, forKey: .duration) ?? 0
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(clip, forKey: .clip)
        try c.encode(kind?.rawValue ?? "none", forKey: .kind)
        if kind != nil { try c.encode(duration, forKey: .duration) }
    }

    public func apply(to doc: inout Document) throws -> Diff {
        guard let kind else {
            return try doc.replaceClip(clip) { c in
                guard c.transition != nil else { throw KernelError.invalid("片段 \(clip) 开头没有转场") }
                c.transition = nil
            }
        }
        let transition = Transition(kind: kind, duration: duration)
        try doc.checkTransition(transition, on: clip)
        return try doc.replaceClip(clip) { $0.transition = transition }
    }
}
