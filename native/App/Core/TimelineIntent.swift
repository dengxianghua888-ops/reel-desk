// 时间线和属性栏发出的意图，和它们对应的内核命令（纯函数，快测覆盖）。组件只发意图、不改作品（11 第 1.4 节）；
// 编辑页把意图排进命令链（EditQueue），轮到时按当前文档定位成一条已登记的命令，以 user 身份交给引擎
// （不变量第 4 条）。一个手势一个意图、一条命令、一步撤销：拖动和裁切过程中只画预览，松手才发。
//
// 意图里只带片段 id 和相对量（剪在片段里的哪儿、拖了多少），不带发出时切片上的绝对位置：排在前面的命令
// 可能已经挪过时间线（比如连着波纹删 A、B，删完 A 后 B 已经挪到 A 的位置）。轮到时片段不在了就丢掉这一条。
import Foundation
import Kernel

enum TimelineIntent: Equatable, Sendable {
    /// 把片段挪 `by`（不早于 0），放到 `track` 上（move_clip）。
    case move(clip: String, track: String, by: Ticks)
    /// 改入点或出点（trim_clip）。
    case trim(clip: String, edge: ClipPart, by: Ticks, ripple: Bool)
    /// 在片段开头往后 `offset` 处切开（split_clip）。右半用新 id。
    case split(clip: String, offset: Ticks)
    /// 删掉片段，留下空隙（delete_clip）。
    case delete(clip: String)
    /// 删掉片段占的那一段，同轨道后面的跟上（ripple_delete）。
    case rippleDelete(clip: String)
    /// 在 `at` 处加一段文字（add_text）：放在那段时间空着的文字轨上，都占着就新开一条。
    case addText(at: Ticks, text: String)
    /// 改标题的文字（edit_text，属性栏发）。
    case editText(clip: String, text: String)
    /// 把素材整段接到第一条视频轨的末尾（insert_clip，素材栏双击发）。
    case append(asset: String, length: Ticks)
    /// 把素材整段叠在画面上，从 `at` 起（insert_clip，素材栏右键发）：轨道按 `overlayTrack` 找，没有合适的就新开一条。
    case overlay(asset: String, length: Ticks, at: Ticks)
    /// 改片段画面或音量的一项（属性栏发）。这一项有关键帧时改的是素材时间 `at` 上的关键帧（set_keyframe，
    /// 那一刻原有的过渡方式不变；没有就新加一个），没有关键帧时改静态值（set_transform、set_volume）。`at` 是
    /// 发出时内核换算的素材时间：前面排着的命令挪了片段，它对的还是同一帧画面。
    case setProperty(clip: String, property: ClipProperty, value: Int, at: Ticks)
    /// 在素材时间 `at` 打一个关键帧（◆、改过渡方式）。`curve` 为 nil：那一刻已有就保留它的，没有就是 linear。
    case setKeyframe(clip: String, property: ClipProperty, at: Ticks, value: Int, curve: KeyframeCurve?)
    /// 删掉素材时间 `at` 上的关键帧（◆）。
    case removeKeyframe(clip: String, property: ClipProperty, at: Ticks)
    /// 改蒙版的一项（属性栏发）：轮到时套在当前的蒙版上（set_mask；选「无」是 remove_mask）。
    case editMask(clip: String, edit: ShapeEdit)
    /// 改模糊强度（set_blur，区域照旧；0 是去掉模糊）。
    case setBlur(clip: String, amount: Int)
    /// 改模糊区域的一项（set_blur，强度照旧）。
    case editBlurRegion(clip: String, edit: ShapeEdit)

    /// 新加的文字摆在画面正中、字号 96（按 1080 高算）。
    static let defaultTitle = (x: 500, y: 500, size: 96)
    /// 新加的文字默认多长。
    static let defaultTextLength = 3 * TimeBase.perSecond

    /// 轮到时定位的结果：一条命令，或者丢掉（说明原因）。
    enum Resolution: Sendable {
        case run(any EditCommand)
        case drop(String)
    }

    /// 按当前文档定位成命令。找片段、找空着的文字轨都按 id 或时间二分，不扫全部片段。
    func resolve(in doc: Document, newID: () -> String = { UUID().uuidString.lowercased() }) -> Resolution {
        let gone = Resolution.drop(UIText.clipGone)
        switch self {
        case let .move(clip, track, by):
            guard let c = doc.clip(clip)?.clip else { return gone }
            guard doc.track(track) != nil else { return .drop(UIText.trackGone) }
            return .run(MoveClip(clip: clip, track: track, start: max(0, c.start + by)))
        case let .trim(clip, edge, by, ripple):
            guard doc.clip(clip) != nil else { return gone }
            return .run(TrimClip(clip: clip, edge: edge == .inEdge ? .inPoint : .outPoint, by: by, ripple: ripple))
        case let .split(clip, offset):
            guard let c = doc.clip(clip)?.clip else { return gone }
            guard offset > 0, offset < c.duration else { return .drop(UIText.splitOutside) }
            return .run(SplitClip(clip: clip, at: c.start + offset, newID: newID()))
        case let .delete(clip):
            guard doc.clip(clip) != nil else { return gone }
            return .run(DeleteClip(clip: clip, ripple: false))
        case let .rippleDelete(clip):
            guard let (track, c) = doc.clip(clip) else { return gone }
            return .run(RippleDelete(start: c.start, end: c.end, tracks: [track], newID: newID()))
        case let .addText(at, text):
            let end = at + Self.defaultTextLength
            let d = Self.defaultTitle
            return .run(AddText(track: Self.textTrack(free: at..<end, in: doc), id: newID(), start: at, end: end,
                                title: Title(text: text, size: d.size), x: d.x, y: d.y))
        case let .editText(clip, text):
            guard doc.clip(clip) != nil else { return gone }
            return .run(EditText(clip: clip, text: text))
        case let .append(asset, length):
            guard doc.assets[asset] != nil else { return .drop(UIText.assetGone) }
            let at = Self.appendPoint(doc)
            return .run(InsertClip(track: at.track, clip: Clip(id: newID(), asset: asset, sourceIn: 0, sourceOut: length,
                                                              start: at.start)))
        case let .overlay(asset, length, at):
            guard doc.assets[asset] != nil else { return .drop(UIText.assetGone) }
            return .run(InsertClip(track: Self.overlayTrack(free: at..<(at + length), in: doc),
                                   clip: Clip(id: newID(), asset: asset, sourceIn: 0, sourceOut: length, start: at)))
        case let .setProperty(clip, property, value, at):
            guard let c = doc.clip(clip)?.clip else { return gone }
            return Self.setting(c, property, min(max(value, property.range.lowerBound), property.range.upperBound), at: at)
        case let .setKeyframe(clip, property, at, value, curve):
            guard let c = doc.clip(clip)?.clip else { return gone }
            return Self.keyframe(c, property, at, value, curve)
        case let .removeKeyframe(clip, property, at):
            guard let c = doc.clip(clip)?.clip else { return gone }
            guard c.keys[property].contains(where: { $0.t == at }) else { return .drop(UIText.keyGone) }
            return .run(RemoveKeyframe(clip: clip, property: property, t: at))
        case let .editMask(clip, edit):
            guard let c = doc.clip(clip)?.clip else { return gone }
            return ShapeField.maskCommand(c, edit)
        case let .setBlur(clip, amount):
            guard let c = doc.clip(clip)?.clip else { return gone }
            return ShapeField.blurCommand(c, amount: amount)
        case let .editBlurRegion(clip, edit):
            guard let c = doc.clip(clip)?.clip else { return gone }
            return ShapeField.blurCommand(c, region: edit)
        }
    }

    /// 在 `at` 设关键帧（同一刻已有就覆盖）；`curve` 为 nil 时那一刻原有的过渡方式不变。和现在一样就不发。
    private static func keyframe(_ c: Clip, _ p: ClipProperty, _ at: Ticks, _ value: Int,
                                 _ curve: KeyframeCurve?) -> Resolution {
        let v = min(max(value, p.range.lowerBound), p.range.upperBound)
        let same = c.keys[p].first { $0.t == at }
        let next = curve ?? same?.curve ?? .linear
        if let same, same.v == v, same.curve == next { return .drop(UIText.noChange) }
        return .run(SetKeyframe(clip: c.id, property: p, t: at, v: v, curve: next))
    }

    /// 改一项属性的命令：有关键帧改关键帧，没有改静态值；和现在一样就不发（内核会报没有改动）。
    private static func setting(_ c: Clip, _ p: ClipProperty, _ v: Int, at: Ticks) -> Resolution {
        if !c.keys[p].isEmpty { return keyframe(c, p, at, v, nil) }
        if c.staticValue(p) == v { return .drop(UIText.noChange) }
        var t = SetTransform(clip: c.id)
        switch p {
        case .x: t.x = v
        case .y: t.y = v
        case .scale: t.scale = v
        case .rotation: t.rotation = v
        case .opacity: t.opacity = v
        case .volume: return .run(SetVolume(clip: c.id, volume: v))
        }
        return .run(t)
    }

    /// 素材接在哪儿：第一条视频轨（第一个片段不是标题的轨道）的末尾；没有就新开一条，id 用 v1、v2……里
    /// 第一个没被占的。只看每条轨道的头一个和末尾，不扫片段。
    static func appendPoint(_ doc: Document) -> (track: String, start: Ticks) {
        if let i = firstVideoTrack(doc) { return (doc.tracks[i].id, doc.tracks[i].end) }
        return (freshTrackID("v", doc), 0)
    }

    private static func firstVideoTrack(_ doc: Document) -> Int? {
        doc.tracks.firstIndex { $0.clips.first.map { $0.title == nil } ?? false }
    }

    /// 叠在画面上放哪条：第一条视频轨之上、`range` 这段时间空着、再往上也没有画面压着它的一条；没有就新开（新轨道
    /// 排在最后，画在最上面）。第一个片段没有画面的轨道（文字、音频）不算。
    static func overlayTrack(free range: Range<Ticks>, in doc: Document) -> String {
        var found: String?
        for t in doc.tracks[(firstVideoTrack(doc) ?? doc.tracks.endIndex)...].dropFirst()
        where t.clips.first.flatMap({ doc.assets[$0.asset] })?.hasPicture == true {
            if !isFree(t, range) { found = nil } else if found == nil { found = t.id }
        }
        return found ?? freshTrackID("v", doc)
    }

    /// `range` 这段时间空着的第一条文字轨；都占着就新开一条。每条文字轨按时间二分，不扫片段。
    static func textTrack(free range: Range<Ticks>, in doc: Document) -> String {
        for t in doc.tracks where t.clips.first?.title != nil && isFree(t, range) { return t.id }
        return freshTrackID("t", doc)
    }

    /// 轨道上 `range` 这段时间没有片段。按时间二分。
    private static func isFree(_ t: Track, _ range: Range<Ticks>) -> Bool {
        let i = TimelineSlice.firstEnding(after: range.lowerBound, in: t.clips)
        return i == t.clips.count || t.clips[i].start >= range.upperBound
    }

    /// `prefix` 加 1、2、3……里第一个没被占的轨道 id。
    private static func freshTrackID(_ prefix: String, _ doc: Document) -> String {
        let ids = Set(doc.tracks.map(\.id))
        let n = (1...).first { !ids.contains("\(prefix)\($0)") } ?? 1
        return "\(prefix)\(n)"
    }

    /// 按 S：在播放头处（对到画布的帧格，和剃刀一样）切开选中的片段；没选中或播放头不在它里面，就切播放头下
    /// 最上面那条轨道的片段。
    static func split(at: Ticks, selected: String?, in slice: TimelineSlice) -> TimelineIntent? {
        func cut(_ c: SliceClip) -> TimelineIntent? {
            let offset = TimelineEdit.quantize(at, frame: c.frame) - c.clip.start
            return offset > 0 && offset < c.clip.duration ? .split(clip: c.clip.id, offset: offset) : nil
        }
        if let selected, let hit = slice.clip(selected), let i = cut(hit.clip) { return i }
        for t in slice.tracks where !t.sampled {
            if let c = t.clips.first(where: { $0.clip.start < at && at < $0.clip.end }), let i = cut(c) { return i }
        }
        return nil
    }
}

extension Asset {
    /// 有画面，能叠在画面上。纯音频、LUT 没有。
    var hasPicture: Bool { media.width > 0 && media.height > 0 }
}
