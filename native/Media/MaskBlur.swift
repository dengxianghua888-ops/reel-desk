// 蒙版和模糊（内核 `Mask`、`Blur`，定义和单位见 Kernel/Effects.swift）。都在缩好的片段画面上做：左下角在原点、
// `size` 大，Core Image 坐标；合成器的 `CanvasRender.dress` 按「缩好 → 模糊 → 蒙版 → 不透明度 → 摆上画布」调，
// 素材层和标题层同一条。
//
// - 蒙版先画成一张透明度图：矩形是裁出来的一块，椭圆是放射渐变（边上 1 像素的过渡）拉成椭圆，绕形状中心转（内核
//   顺时针为正、左上原点，这里翻过来）。羽化是对这张图做高斯，σ = 羽化宽度 / 2.56（羽化宽度的定义在 Effects.swift
//   的 feather 上）。反转是整块画面减去它，所以羽化在反转前后一样宽。
// - 模糊是高斯，半径 = 强度 / 1000 × 画面短边。先把边上的像素往外延（clampedToExtent）再模糊、裁回画面大小：
//   不延的话边上混进外面的透明，四周发黑。带区域时用区域的透明度图把模糊过的盖在原样的上面，区域外一个像素都不动。
import CoreImage
import Foundation
import Kernel

extension CanvasRender {
    static func blurred(_ image: CIImage, _ blur: Blur, size: CGSize) -> CIImage {
        let extent = CGRect(origin: .zero, size: size)
        let radius = Double(blur.amount) / 1000 * min(size.width, size.height)
        let soft = image.clampedToExtent().applyingGaussianBlur(sigma: radius).cropped(to: extent)
        guard let region = blur.region else { return soft }
        return soft.applyingFilter("CIBlendWithAlphaMask", parameters: [
            kCIInputBackgroundImageKey: image, kCIInputMaskImageKey: alpha(region, size: size),
        ])
    }

    static func masked(_ image: CIImage, _ mask: Mask, size: CGSize) -> CIImage {
        image.applyingFilter("CIBlendWithAlphaMask", parameters: [
            kCIInputBackgroundImageKey: CIImage.empty(), kCIInputMaskImageKey: alpha(mask, size: size),
        ])
    }

    /// 蒙版的透明度图：形状里 1、外面 0（反转倒过来），只在画面范围里有。
    static func alpha(_ mask: Mask, size: CGSize) -> CIImage {
        let extent = CGRect(origin: .zero, size: size)
        let w = CGFloat(mask.w) / 1000 * size.width, h = CGFloat(mask.h) / 1000 * size.height
        let shape: CIImage
        switch mask.shape {
        case .rect:
            shape = CIImage(color: .white).cropped(to: CGRect(x: -w / 2, y: -h / 2, width: w, height: h))
        case .ellipse:
            let r = max(w, h) / 2
            let disc = CIFilter(name: "CIRadialGradient", parameters: [
                "inputCenter": CIVector(x: 0, y: 0), "inputRadius0": max(0, r - 0.5), "inputRadius1": r + 0.5,
                "inputColor0": CIColor.white, "inputColor1": CIColor.clear,
            ])?.outputImage ?? CIImage.empty()
            shape = disc.cropped(to: CGRect(x: -r - 1, y: -r - 1, width: 2 * r + 2, height: 2 * r + 2))
                .transformed(by: CGAffineTransform(scaleX: w / (2 * r), y: h / (2 * r)))
        }
        let angle = -CGFloat(mask.rotation) / 10 * .pi / 180   // 内核顺时针为正
        var a = shape.transformed(by: CGAffineTransform(rotationAngle: angle).concatenating(CGAffineTransform(
            translationX: CGFloat(mask.x) / 1000 * size.width, y: size.height - CGFloat(mask.y) / 1000 * size.height)))
        let feather = CGFloat(mask.feather) / 1000 * min(size.width, size.height)
        if feather > 0 { a = a.applyingGaussianBlur(sigma: feather / 2.56) }
        if mask.inverted {
            a = CIImage(color: .white).cropped(to: extent)
                .applyingFilter("CISourceOutCompositing", parameters: [kCIInputBackgroundImageKey: a])
        }
        return a.cropped(to: extent)
    }
}
