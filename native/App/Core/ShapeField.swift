// 属性栏里的蒙版和模糊（K-13b 的 set_mask、remove_mask、set_blur，纯函数，快测覆盖）。蒙版和模糊区域是同一种
// 形状（Mask）：矩形或椭圆，中心 x、y 和宽高 w、h 是千分之一片段画面，旋转 0.1 度，羽化千分之一短边；显示
// 都是十分之一（%、°），和画面那一组一样。模糊强度 0…100 照原样显示，0 是没有模糊。
//
// 一次改一项：意图里只带改的那一项（`ShapeEdit`），轮到时套在当前文档里那份形状上，不会把排在前面的
// 命令或 Agent 刚改的别的项盖回去。
import Foundation
import Kernel

/// 形状的一项改动。
enum ShapeEdit: Equatable, Sendable {
    /// 选形状；nil 是蒙版选「无」（remove_mask）、模糊区域选「整个画面」。
    case shape(Mask.Shape?)
    /// 改一项数值（中心、宽高、旋转、羽化）。
    case number(Mask.Field, Int)
    case inverted(Bool)
}

enum ShapeField {
    /// 一项数值的单位：旋转是度，其余是百分比。范围是内核的 `Mask.range(of:)`。
    static func unit(_ f: Mask.Field) -> String { f == .rotation ? "°" : "%" }

    /// 模糊强度的范围：0 是去掉，其余是内核的 `Blur.amountRange`。
    static let blurRange = 0...Blur.amountRange.upperBound

    /// 刚选上形状时怎么摆：正中，宽高各一半。
    static func fresh(_ shape: Mask.Shape) -> Mask { Mask(shape: shape, x: 500, y: 500, w: 500, h: 500) }

    /// 把一项改动套在 `current` 上。选形状：原来没有就按 `fresh` 摆一个，有就只换形状；选 nil 得 nil。改数值、
    /// 反转：原来没有形状就改不了，原样返回（nil）。数值夹到范围里。
    static func apply(_ e: ShapeEdit, to current: Mask?) -> Mask? {
        if case .shape(let s) = e {
            guard let s else { return nil }
            var m = current ?? fresh(s)
            m.shape = s
            return m
        }
        guard var m = current else { return nil }
        switch e {
        case .number(let f, let v):
            let r = Mask.range(of: f)
            m[f] = min(max(v, r.lowerBound), r.upperBound)
        case .inverted(let b): m.inverted = b
        case .shape: break
        }
        return m
    }

    /// 改蒙版落成哪条命令：去掉的 remove_mask，其余 set_mask（整个蒙版）；和现在一样的不发。
    static func maskCommand(_ c: Clip, _ e: ShapeEdit) -> TimelineIntent.Resolution {
        let next = apply(e, to: c.mask)
        if next == c.mask { return .drop(UIText.noChange) }
        return .run(next.map { SetMask(clip: c.id, mask: $0) as any EditCommand } ?? RemoveMask(clip: c.id))
    }

    /// 改模糊强度：set_blur，区域照旧（0 是去掉模糊）。
    static func blurCommand(_ c: Clip, amount: Int) -> TimelineIntent.Resolution {
        let a = min(max(amount, blurRange.lowerBound), blurRange.upperBound)
        if a == (c.blur?.amount ?? 0) { return .drop(UIText.noChange) }
        return .run(SetBlur(clip: c.id, amount: a, region: a == 0 ? nil : c.blur?.region))
    }

    /// 改模糊区域：set_blur，强度照旧。没有模糊时改不了（模糊刚被去掉）。
    static func blurCommand(_ c: Clip, region e: ShapeEdit) -> TimelineIntent.Resolution {
        guard let blur = c.blur else { return .drop(UIText.blurGone) }
        let next = apply(e, to: blur.region)
        if next == blur.region { return .drop(UIText.noChange) }
        return .run(SetBlur(clip: c.id, amount: blur.amount, region: next))
    }
}
