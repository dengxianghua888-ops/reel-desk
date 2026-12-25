// 效果：画面变换、音量、关键帧、蒙版、模糊。都是片段上的可选字段：不写就是默认值，没有效果的片段编码出来
// 和以前一样。改它们的命令（EffectCommands.swift）和 edit_text 一个路子，拿走原片段、放上改过的，所以差异
// 不加字段；撤销、重放、草稿冲突、变更流的 range（这个片段的 [start, end)）都是现成的。M-5 的缓存键是片段
// 除 id、start 以外的全部字段，效果参数自动算进去。
//
// 数值都是整数，规范 JSON 和重放比对没有浮点误差。插值只有一处（`Clip.value(_:at:)`），时间线时间和素材时间
// 的换算也只有一处（`Clip.sourceTime(atTimeline:)`）：媒体线渲染、界面线显示和打关键帧都调它们（不变量第 8 条）。
import Foundation

/// 片段画面怎么摆。默认值（`Transform()`）就是升级前 CompositionBuilder 的摆法：素材尺寸和画面一样时
/// 逐帧不变。（以前不同尺寸混剪时，小素材按原像素贴在左上角，那是早期实现的毛病，不保留。）
public struct Transform: Codable, Equatable, Hashable, Sendable {
    /// 片段画面中心在画面上的位置，千分之一画宽、画高（左上角是原点，500 是正中）。可以出画，-2000…3000，
    /// 滑进滑出要用。标题是文字中心的位置（clip-v4 及以前的 title.x、y）。
    public var x: Int
    public var y: Int
    /// 缩放，千分比，0…10000。1000：素材等比放进画面、居中（和画面同尺寸就是铺满）；标题是 title.size 定的字号。
    public var scale: Int
    /// 绕片段画面中心转，0.1 度，顺时针为正，-36000…36000（正反各十圈）。
    public var rotation: Int
    /// 不透明度，千分比，0 全透明，1000 不透明。
    public var opacity: Int

    public init(x: Int = 500, y: Int = 500, scale: Int = 1000, rotation: Int = 0, opacity: Int = 1000) {
        self.x = x
        self.y = y
        self.scale = scale
        self.rotation = rotation
        self.opacity = opacity
    }

    enum CodingKeys: String, CodingKey { case x, y, scale, rotation, opacity }

    /// 少写的项按默认值。
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Transform()
        x = try c.decodeIfPresent(Int.self, forKey: .x) ?? d.x
        y = try c.decodeIfPresent(Int.self, forKey: .y) ?? d.y
        scale = try c.decodeIfPresent(Int.self, forKey: .scale) ?? d.scale
        rotation = try c.decodeIfPresent(Int.self, forKey: .rotation) ?? d.rotation
        opacity = try c.decodeIfPresent(Int.self, forKey: .opacity) ?? d.opacity
    }
}

/// 能做关键帧动画的属性。
public enum ClipProperty: String, Codable, CaseIterable, Sendable {
    case x, y, scale, rotation, opacity
    /// 音量，千分比（见 `Clip.volume`）。
    case volume

    /// 取值范围，单位见 `Transform` 和 `Clip.volume`。
    public var range: ClosedRange<Int> {
        switch self {
        case .x, .y: return -2000...3000
        case .scale: return 0...10000
        case .rotation: return -36000...36000
        case .opacity: return 0...1000
        case .volume: return 0...4000
        }
    }
}

/// 一个关键帧到下一个之间怎么过渡（由前一个关键帧的 curve 定）。
public enum KeyframeCurve: String, Codable, Sendable {
    /// 匀速。
    case linear
    /// 保持这一帧的值，到下一个关键帧跳过去。
    case hold
    /// 固定的缓入缓出：进度 u 换成 3u² − 2u³，不带手柄。
    case ease
}

public struct Keyframe: Codable, Equatable, Hashable, Sendable {
    /// 素材时间（和 sourceIn、sourceOut 同一条轴），flick。可以落在入出点外面：裁回去还能用。
    public var t: Ticks
    public var v: Int
    public var curve: KeyframeCurve

    public init(t: Ticks, v: Int, curve: KeyframeCurve = .linear) {
        self.t = t
        self.v = v
        self.curve = curve
    }
}

/// 片段上的全部关键帧：每个属性一串，按 t 严格递增。没有关键帧的属性不出现（编码里也没有）。
public struct KeyframeSet: Codable, Equatable, Hashable, Sendable {
    private var table: [ClipProperty: [Keyframe]] = [:]

    public init() {}

    public subscript(_ p: ClipProperty) -> [Keyframe] {
        get { table[p] ?? [] }
        set { table[p] = newValue.isEmpty ? nil : newValue }
    }

    public var isEmpty: Bool { table.isEmpty }

    /// 有关键帧的属性，按 `ClipProperty.allCases` 的顺序。
    public var properties: [ClipProperty] { ClipProperty.allCases.filter { table[$0] != nil } }

    /// 第一个 t 不小于 `t` 的关键帧下标（二分）。
    static func lowerBound(_ keys: [Keyframe], _ t: Ticks) -> Int {
        var lo = 0, hi = keys.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if keys[mid].t < t { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode([String: [Keyframe]].self)
        for (name, keys) in raw where !keys.isEmpty {
            guard let p = ClipProperty(rawValue: name) else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "不认识的属性 \(name)"))
            }
            table[p] = keys
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(Dictionary(uniqueKeysWithValues: table.map { ($0.key.rawValue, $0.value) }))
    }
}

/// 蒙版：只留下形状里面（`inverted` 时留下外面）。坐标都相对片段自己那块画面（按 scale 1000 摆好、还没做
/// transform 时的那块），跟着 transform 一起动。这一轮不做动画。
public struct Mask: Codable, Equatable, Hashable, Sendable {
    public enum Shape: String, Codable, Sendable { case rect, ellipse }

    /// 数值的几项。范围见 `range(of:)`，放上片段时按它验，参数说明里的上下限也取它。
    public enum Field: String, CaseIterable, Sendable { case x, y, w, h, rotation, feather }

    public var shape: Shape
    /// 形状中心，千分之一片段画面的宽、高，-1000…2000。
    public var x: Int
    public var y: Int
    /// 宽、高，千分之一片段画面的宽、高，1…3000。
    public var w: Int
    public var h: Int
    /// 绕形状中心转，0.1 度，顺时针为正，-1800…1800。
    public var rotation: Int
    /// 羽化宽度，千分之一片段画面的短边，0…500；0 是硬边。
    /// 羽化宽度 = 边缘从 10% 到 90% 的过渡带宽度，遮罩高斯 σ = 宽度 / 2.56（2 × 1.2816σ）；形状的边落在 50% 处。
    public var feather: Int
    public var inverted: Bool

    /// 一项的取值范围，单位见各字段。界面夹数字、内核验、参数说明都用这一份。
    public static func range(of f: Field) -> ClosedRange<Int> {
        switch f {
        case .x, .y: return -1000...2000
        case .w, .h: return 1...3000
        case .rotation: return -1800...1800
        case .feather: return 0...500
        }
    }

    /// 一项的值。
    public subscript(_ f: Field) -> Int {
        get {
            switch f {
            case .x: return x
            case .y: return y
            case .w: return w
            case .h: return h
            case .rotation: return rotation
            case .feather: return feather
            }
        }
        set {
            switch f {
            case .x: x = newValue
            case .y: y = newValue
            case .w: w = newValue
            case .h: h = newValue
            case .rotation: rotation = newValue
            case .feather: feather = newValue
            }
        }
    }

    public init(shape: Shape, x: Int, y: Int, w: Int, h: Int, rotation: Int = 0, feather: Int = 0, inverted: Bool = false) {
        self.shape = shape
        self.x = x
        self.y = y
        self.w = w
        self.h = h
        self.rotation = rotation
        self.feather = feather
        self.inverted = inverted
    }

    enum CodingKeys: String, CodingKey { case shape, x, y, w, h, rotation, feather, inverted }

    /// rotation、feather、inverted 不写按 0、0、false。
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        shape = try c.decode(Shape.self, forKey: .shape)
        x = try c.decode(Int.self, forKey: .x)
        y = try c.decode(Int.self, forKey: .y)
        w = try c.decode(Int.self, forKey: .w)
        h = try c.decode(Int.self, forKey: .h)
        rotation = try c.decodeIfPresent(Int.self, forKey: .rotation) ?? 0
        feather = try c.decodeIfPresent(Int.self, forKey: .feather) ?? 0
        inverted = try c.decodeIfPresent(Bool.self, forKey: .inverted) ?? false
    }

    /// 参数说明里的属性（set_mask 平铺在参数里，set_blur 的 region 是一个对象）。
    static var schemaProperties: [String: Schema.Node] {
        func number(_ f: Field, _ description: String) -> Schema.Node {
            let r = range(of: f)
            return Schema.integer(description, minimum: Int64(r.lowerBound), maximum: Int64(r.upperBound))
        }
        return [
            "shape": ["type": "string", "enum": ["rect", "ellipse"], "description": "形状：rect 矩形、ellipse 椭圆"],
            "x": number(.x, "形状中心的横向位置，千分之一片段画面宽（500 正中）"),
            "y": number(.y, "形状中心的纵向位置，千分之一片段画面高（500 正中）"),
            "w": number(.w, "宽，千分之一片段画面宽（1000 和画面一样宽）"),
            "h": number(.h, "高，千分之一片段画面高"),
            "rotation": number(.rotation, "旋转，0.1 度，顺时针为正；不给是 0"),
            "feather": number(.feather, "羽化宽度，千分之一片段画面短边；不给是 0（硬边）"),
            "inverted": Schema.boolean("反转：为真时作用于形状外面；不给是 false"),
        ]
    }

    func validate(_ what: String) throws {
        for f in Field.allCases where !Self.range(of: f).contains(self[f]) {
            throw KernelError.invalid("\(what)的 \(f.rawValue) 超出范围 \(Self.range(of: f))")
        }
    }
}

/// 模糊。
public struct Blur: Codable, Equatable, Hashable, Sendable {
    /// 强度：高斯模糊半径，千分之一片段画面的短边，范围见 `amountRange`。
    public var amount: Int

    /// 强度的范围。set_blur 另外收 0，表示去掉模糊。
    public static let amountRange: ClosedRange<Int> = 1...100
    /// 只模糊这一块（打码）；nil 是整个片段画面。`inverted` 为真时模糊这块以外。
    public var region: Mask?

    public init(amount: Int, region: Mask? = nil) {
        self.amount = amount
        self.region = region
    }
}

extension Clip {
    /// 时间线时间 `t` 对应的素材时间（关键帧的 t 用这条轴）。不管 `t` 在不在片段里，照直换算。
    public func sourceTime(atTimeline t: Ticks) -> Ticks { sourceIn + (t - start) }

    /// 素材时间 `t` 在时间线上的位置（画关键帧的小菱形用）。
    public func timelineTime(atSource t: Ticks) -> Ticks { start + (t - sourceIn) }

    /// 属性的静态值（没有关键帧时生效）。
    public func staticValue(_ p: ClipProperty) -> Int {
        switch p {
        case .x: return transform.x
        case .y: return transform.y
        case .scale: return transform.scale
        case .rotation: return transform.rotation
        case .opacity: return transform.opacity
        case .volume: return volume
        }
    }

    mutating func setStatic(_ p: ClipProperty, _ v: Int) {
        switch p {
        case .x: transform.x = v
        case .y: transform.y = v
        case .scale: transform.scale = v
        case .rotation: transform.rotation = v
        case .opacity: transform.opacity = v
        case .volume: volume = v
        }
    }

    /// 属性在素材时间 `t` 的值。没有关键帧时是静态值。有关键帧时：第一个之前取第一个的值，最后一个之后取最后一个
    /// 的值；两个之间按前一个的 curve 过渡。二分查找，O(log k)。返回小数：慢慢滑动时不会一格一格地跳。
    public func value(_ p: ClipProperty, at t: Ticks) -> Double {
        let keys = self.keys[p]
        guard let first = keys.first, let last = keys.last else { return Double(staticValue(p)) }
        if t <= first.t { return Double(first.v) }
        if t >= last.t { return Double(last.v) }
        let i = KeyframeSet.lowerBound(keys, t)
        let b = keys[i]
        if b.t == t { return Double(b.v) }
        let a = keys[i - 1]
        var u = Double(t - a.t) / Double(b.t - a.t)
        switch a.curve {
        case .hold: return Double(a.v)
        case .linear: break
        case .ease: u = u * u * (3 - 2 * u)
        }
        return Double(a.v) + Double(b.v - a.v) * u
    }

    /// 效果字段的范围和关键帧顺序（放上片段时由 `Document.validateShape` 调）。
    func validateEffects() throws {
        for p in ClipProperty.allCases {
            guard p.range.contains(staticValue(p)) else { throw KernelError.invalid("片段 \(id) 的 \(p.rawValue) 超出范围 \(p.range)") }
            let keys = self.keys[p]
            for (i, k) in keys.enumerated() {
                guard k.t >= 0, p.range.contains(k.v) else {
                    throw KernelError.invalid("片段 \(id) 的 \(p.rawValue) 关键帧时间为负或值超出范围 \(p.range)")
                }
                guard i == 0 || keys[i - 1].t < k.t else {
                    throw KernelError.invalid("片段 \(id) 的 \(p.rawValue) 关键帧没按时间排好或时间重复")
                }
            }
        }
        try mask?.validate("片段 \(id) 的蒙版")
        if let blur {
            guard Blur.amountRange.contains(blur.amount) else {
                throw KernelError.invalid("片段 \(id) 的模糊强度超出 \(Blur.amountRange)")
            }
            try blur.region?.validate("片段 \(id) 的模糊区域")
        }
    }
}
