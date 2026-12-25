// 效果命令：画面变换、音量、关键帧、蒙版、模糊。每条都和 edit_text 一个路子，拿走原片段、放上改过的：一步撤销，
// 差异只有这一个片段，变更流的 range 是它的 [start, end)。改完和原来一样时报不合法（没有改动，不进日志）。
// 字段和单位见 Effects.swift。
import Foundation

extension Document {
    /// 改一个片段：拿走原来的、放上 `change` 改过的。超出范围等不合法的值在放上时报错（validateShape）。
    /// 不复制文档：耗时和片段数无关。
    mutating func replaceClip(_ id: String, _ change: (inout Clip) throws -> Void) throws -> Diff {
        guard let (track, original) = clip(id) else { throw KernelError.invalid("片段 \(id) 不存在") }
        var edited = original
        try change(&edited)
        guard edited != original else { throw KernelError.invalid("片段 \(id) 没有改动") }
        let diff = Diff(removed: [Placed(track: track, clip: original)], added: [Placed(track: track, clip: edited)])
        try apply(diff)
        return diff
    }

    /// 有声音才能调音量：标题和没有音频的素材（静态图）没有。片段不存在的留给 `replaceClip` 报。
    func requireAudio(_ id: String) throws {
        guard let c = clip(id)?.clip else { return }
        guard c.title == nil, assets[c.asset]?.media.hasAudio == true else {
            throw KernelError.invalid("片段 \(id) 没有声音，不能调音量")
        }
    }
}

extension ClipProperty {
    static func schema(_ description: String) -> Schema.Node {
        ["type": "string", "enum": allCases.map(\.rawValue), "description": description]
    }
}

private func range(_ p: ClipProperty, _ description: String) -> Schema.Node {
    Schema.integer("\(description)，\(p.range.lowerBound)…\(p.range.upperBound)",
                   minimum: Int64(p.range.lowerBound), maximum: Int64(p.range.upperBound))
}

// MARK: - 画面变换

/// 改片段画面的静态位置、缩放、旋转、不透明度：只给要改的。这一项已经有关键帧时报错（静态值不生效），去改关键帧。
public struct SetTransform: EditCommand {
    public static let name = "set_transform"
    public static let action = "调整画面"
    public static let summary = "改片段画面的位置、缩放、旋转、不透明度（只给要改的）；标题的位置也用它。某项已有关键帧时报错，改关键帧"
    public static var paramsSchema: String {
        Schema.text(Schema.object([
            "clip": Schema.string("片段 id"),
            "x": range(.x, "画面中心的横向位置，千分之一画宽（500 正中，可以出画）"),
            "y": range(.y, "画面中心的纵向位置，千分之一画高（500 正中，可以出画）"),
            "scale": range(.scale, "缩放，千分比（1000 是等比放进画面）"),
            "rotation": range(.rotation, "旋转，0.1 度，顺时针为正"),
            "opacity": range(.opacity, "不透明度，千分比（1000 不透明）"),
        ], required: ["clip"]))
    }

    public var clip: String
    public var x: Int?
    public var y: Int?
    public var scale: Int?
    public var rotation: Int?
    public var opacity: Int?

    public init(clip: String, x: Int? = nil, y: Int? = nil, scale: Int? = nil, rotation: Int? = nil, opacity: Int? = nil) {
        self.clip = clip
        self.x = x
        self.y = y
        self.scale = scale
        self.rotation = rotation
        self.opacity = opacity
    }

    public func apply(to doc: inout Document) throws -> Diff {
        let given = [(ClipProperty.x, x), (.y, y), (.scale, scale), (.rotation, rotation), (.opacity, opacity)]
            .compactMap { p, v in v.map { (p, $0) } }
        guard !given.isEmpty else { throw KernelError.invalid("没给要改的项") }
        return try doc.replaceClip(clip) { c in
            for (p, v) in given {
                guard c.keys[p].isEmpty else {
                    throw KernelError.invalid("片段 \(clip) 的 \(p.rawValue) 有关键帧，静态值不生效；改关键帧（set_keyframe）")
                }
                c.setStatic(p, v)
            }
        }
    }
}

// MARK: - 音量

public struct SetVolume: EditCommand {
    public static let name = "set_volume"
    public static let action = "调整音量"
    public static let summary = "改片段的音量（千分比，1000 原样）；标题、没有声音的素材不能调；已有音量关键帧时报错，改关键帧"
    public static var paramsSchema: String {
        Schema.text(Schema.object([
            "clip": Schema.string("片段 id"),
            "volume": range(.volume, "音量，千分比（1000 原样，0 静音，4000 约 +12 dB）"),
        ]))
    }

    public var clip: String
    public var volume: Int

    public init(clip: String, volume: Int) {
        self.clip = clip
        self.volume = volume
    }

    public func apply(to doc: inout Document) throws -> Diff {
        try doc.requireAudio(clip)
        return try doc.replaceClip(clip) { c in
            guard c.keys[.volume].isEmpty else {
                throw KernelError.invalid("片段 \(clip) 的音量有关键帧，静态值不生效；改关键帧（set_keyframe）")
            }
            c.volume = volume
        }
    }
}

// MARK: - 关键帧

/// 在素材时间 `t` 设一个关键帧；这个时间已经有就覆盖。时间用素材时间（和片段的 in、out 同一条轴），
/// 时间线上的位置换算成素材时间：t = 位置 − start + in。
public struct SetKeyframe: EditCommand {
    public static let name = "set_keyframe"
    public static let action = "设置关键帧"
    public static let summary = "给片段的某个属性在素材时间 t 设关键帧（同一时间已有就覆盖）；t = 时间线位置 − start + in"
    public static var paramsSchema: String {
        Schema.text(Schema.object([
            "clip": Schema.string("片段 id"),
            "property": ClipProperty.schema("属性：x、y（千分之一画宽高）、scale、opacity、volume（千分比）、rotation（0.1 度）"),
            "t": Schema.ticks("素材时间（和片段的 in、out 同一条轴），可以在入出点外面"),
            "v": Schema.integer("值，单位和范围同 set_transform、set_volume"),
            "curve": ["type": "string", "enum": ["linear", "hold", "ease"],
                      "description": "到下一个关键帧怎么过渡：linear 匀速、hold 不动到下一个再跳、ease 缓入缓出；不给是 linear"],
        ], required: ["clip", "property", "t", "v"]))
    }

    public var clip: String
    public var property: ClipProperty
    public var t: Ticks
    public var v: Int
    public var curve: KeyframeCurve

    public init(clip: String, property: ClipProperty, t: Ticks, v: Int, curve: KeyframeCurve = .linear) {
        self.clip = clip
        self.property = property
        self.t = t
        self.v = v
        self.curve = curve
    }

    enum CodingKeys: String, CodingKey { case clip, property, t, v, curve }

    /// curve 不给是 linear；解码时补上，日志里的参数总是写明。
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        clip = try c.decode(String.self, forKey: .clip)
        property = try c.decode(ClipProperty.self, forKey: .property)
        t = try c.decode(Ticks.self, forKey: .t)
        v = try c.decode(Int.self, forKey: .v)
        curve = try c.decodeIfPresent(KeyframeCurve.self, forKey: .curve) ?? .linear
    }

    public func apply(to doc: inout Document) throws -> Diff {
        if property == .volume { try doc.requireAudio(clip) }
        return try doc.replaceClip(clip) { c in
            var keys = c.keys[property]
            let i = KeyframeSet.lowerBound(keys, t)
            let key = Keyframe(t: t, v: v, curve: curve)
            if i < keys.count, keys[i].t == t { keys[i] = key } else { keys.insert(key, at: i) }
            c.keys[property] = keys
        }
    }
}

/// 删掉素材时间 `t` 上的关键帧。删的是这个属性最后一个关键帧时，把它的值写回静态值，画面不跳。
public struct RemoveKeyframe: EditCommand {
    public static let name = "remove_keyframe"
    public static let action = "删除关键帧"
    public static let summary = "删掉片段某个属性在素材时间 t 的关键帧；删的是最后一个时，它的值留作静态值，画面不跳"
    public static var paramsSchema: String {
        Schema.text(Schema.object([
            "clip": Schema.string("片段 id"),
            "property": ClipProperty.schema("属性"),
            "t": Schema.ticks("关键帧的素材时间"),
        ]))
    }

    public var clip: String
    public var property: ClipProperty
    public var t: Ticks

    public init(clip: String, property: ClipProperty, t: Ticks) {
        self.clip = clip
        self.property = property
        self.t = t
    }

    public func apply(to doc: inout Document) throws -> Diff {
        try doc.replaceClip(clip) { c in
            var keys = c.keys[property]
            let i = KeyframeSet.lowerBound(keys, t)
            guard i < keys.count, keys[i].t == t else {
                throw KernelError.invalid("片段 \(clip) 的 \(property.rawValue) 在 \(t) 没有关键帧")
            }
            let removed = keys.remove(at: i)
            if keys.isEmpty { c.setStatic(property, removed.v) }
            c.keys[property] = keys
        }
    }
}

// MARK: - 蒙版、模糊（K-13b）

extension Document {
    /// 蒙版、模糊、LUT 要片段有画面：标题、带画面的素材有，纯音频没有。片段不存在的留给 `replaceClip` 报。
    func requirePicture(_ id: String, for what: String = "加蒙版或模糊") throws {
        guard let c = clip(id)?.clip else { return }
        guard c.title != nil || (assets[c.asset].map { $0.media.width > 0 && $0.media.height > 0 } ?? false) else {
            throw KernelError.invalid("片段 \(id) 没有画面，不能\(what)")
        }
    }
}

/// 给片段设蒙版（每个片段一个，已有就换掉）：只留下形状里面，`inverted` 时留下外面。坐标相对片段自己的画面，
/// 跟着 transform 一起动。参数平铺：clip 加上蒙版的各项。
public struct SetMask: EditCommand {
    public static let name = "set_mask"
    public static let action = "设置蒙版"
    public static let summary = "给片段设蒙版（矩形或椭圆，已有就换掉）：只显示形状里面，inverted 时显示外面；坐标是片段画面的千分比"
    public static var paramsSchema: String {
        var properties = Mask.schemaProperties
        properties["clip"] = Schema.string("片段 id")
        return Schema.text(Schema.object(properties, required: ["clip", "shape", "x", "y", "w", "h"]))
    }

    public var clip: String
    public var mask: Mask

    public init(clip: String, mask: Mask) {
        self.clip = clip
        self.mask = mask
    }

    private enum CodingKeys: String, CodingKey { case clip }

    /// 蒙版各项和 clip 平铺在同一层；rotation、feather、inverted 不给时解码就补上，日志里的参数总是写全。
    public init(from decoder: Decoder) throws {
        clip = try decoder.container(keyedBy: CodingKeys.self).decode(String.self, forKey: .clip)
        mask = try Mask(from: decoder)
    }

    public func encode(to encoder: Encoder) throws {
        try mask.encode(to: encoder)
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(clip, forKey: .clip)
    }

    public func apply(to doc: inout Document) throws -> Diff {
        try doc.requirePicture(clip)
        return try doc.replaceClip(clip) { $0.mask = mask }
    }
}

public struct RemoveMask: EditCommand {
    public static let name = "remove_mask"
    public static let action = "去掉蒙版"
    public static let summary = "去掉片段的蒙版"
    public static var paramsSchema: String {
        Schema.text(Schema.object(["clip": Schema.string("片段 id")]))
    }

    public var clip: String

    public init(clip: String) { self.clip = clip }

    public func apply(to doc: inout Document) throws -> Diff {
        try doc.replaceClip(clip) { c in
            guard c.mask != nil else { throw KernelError.invalid("片段 \(clip) 没有蒙版") }
            c.mask = nil
        }
    }
}

/// 设模糊：amount 1…100（高斯半径，千分之一片段画面短边）；给 region 只模糊那一块（打码），不给是整个画面；
/// amount 给 0 是去掉模糊。
public struct SetBlur: EditCommand {
    public static let name = "set_blur"
    public static let action = "设置模糊"
    public static let summary = "给片段设模糊（amount \(Blur.amountRange.lowerBound)…\(Blur.amountRange.upperBound)，0 是去掉）；"
        + "给 region 只模糊那一块，比如给脸打码，不给是整个画面"
    public static var paramsSchema: String {
        Schema.text(Schema.object([
            "clip": Schema.string("片段 id"),
            "amount": Schema.integer("强度：高斯模糊半径，千分之一片段画面短边；0 是去掉模糊",
                                     minimum: 0, maximum: Int64(Blur.amountRange.upperBound)),
            "region": Schema.object(Mask.schemaProperties, required: ["shape", "x", "y", "w", "h"],
                                    description: "只模糊这一块（形状和坐标同 set_mask；inverted 为真时模糊这块以外）；不给是整个画面"),
        ], required: ["clip", "amount"]))
    }

    public var clip: String
    public var amount: Int
    public var region: Mask?

    public init(clip: String, amount: Int, region: Mask? = nil) {
        self.clip = clip
        self.amount = amount
        self.region = region
    }

    public func apply(to doc: inout Document) throws -> Diff {
        guard amount >= 0 else { throw KernelError.invalid("模糊强度不能为负") }
        try doc.requirePicture(clip)
        return try doc.replaceClip(clip) { $0.blur = amount == 0 ? nil : Blur(amount: amount, region: region) }
    }
}
