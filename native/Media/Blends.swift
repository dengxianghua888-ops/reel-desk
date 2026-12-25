// 转场和调色怎么画（合成器 Compositor.swift 调）。窗口在哪、两边停不停帧只看内核的 `Document.transitionWindow`
// （第 8 条），组装（CompositionBuilder）照它把前片多放、本片提前放在两条合成视频轨上，这里只按进度 p 把两张画面合起来。
//
// - 合起来的两张：出去的是前片摆好叠在下面几层上（淡入时就是下面几层本身，没有下面的就是黑），进来的是本片摆好叠在
//   下面几层上。p = (这一帧的时间 − 窗口起点) / 窗口长，窗口中点是 0.5。
// - 叠化：两张按 p 混（Core Image 的工作空间是线性光，和不透明度同一个空间）。闪黑：前一半出去的那张混向黑，后一半
//   从黑混向进来的那张，中点全黑。
// - 擦除：一条硬边扫过画面，扫过的地方是进来的那张。走蒙版那条路（MaskBlur.swift 的 `alpha`）：扫过的地方是一个矩形
//   蒙版，边在 p 处；单位和内核的蒙版一样是千分比，边的位置取整到千分之一。方向是边移动的方向，wipe_left 从右往左扫。
// - LUT：在片段画面上最先套（缩好之前），颜色立方体按出画的色彩空间读写（LUT 作用在时间线编码后的 RGB 上）；强度
//   amount 不到 1000 时和原样的按 amount / 1000 混，0 时不套（和没加 LUT 一模一样）。
import CoreImage
import Foundation
import Kernel

extension CanvasRender {
    /// `from` 按 `kind` 在进度 `p`（0…1）换成 `to`。两张都已经铺在画布上。
    static func transition(_ kind: Transition.Kind, from: CIImage, to: CIImage, progress p: Double, canvas: CGSize) -> CIImage {
        switch kind {
        case .dissolve:
            return mix(from, to, p)
        case .dipToBlack:
            let black = CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: canvas))
            return p < 0.5 ? mix(from, black, 2 * p) : mix(black, to, 2 * p - 1)
        case .wipeLeft, .wipeRight, .wipeUp, .wipeDown:
            return to.applyingFilter("CIBlendWithAlphaMask", parameters: [
                kCIInputBackgroundImageKey: from, kCIInputMaskImageKey: alpha(wipe(kind, p), size: canvas),
            ])
        }
    }

    /// 擦除扫过的那块：一个画布大的矩形，一条边落在 p 处（内核坐标，左上原点，千分比）。
    static func wipe(_ kind: Transition.Kind, _ p: Double) -> Mask {
        let edge = Int((p * 1000).rounded())
        switch kind {
        case .wipeLeft: return Mask(shape: .rect, x: 1000 - edge + 500, y: 500, w: 1000, h: 1000)   // 扫过右边
        case .wipeRight: return Mask(shape: .rect, x: edge - 500, y: 500, w: 1000, h: 1000)         // 扫过左边
        case .wipeUp: return Mask(shape: .rect, x: 500, y: 1000 - edge + 500, w: 1000, h: 1000)     // 扫过下面
        default: return Mask(shape: .rect, x: 500, y: edge - 500, w: 1000, h: 1000)                 // 往下：扫过上面
        }
    }

    /// 按 t（0…1）从 a 混到 b。
    static func mix(_ a: CIImage, _ b: CIImage, _ t: Double) -> CIImage {
        if t <= 0 { return a }
        if t >= 1 { return b }
        return a.applyingFilter("CIDissolveTransition", parameters: [kCIInputTargetImageKey: b, kCIInputTimeKey: t])
    }

    /// 套 LUT，按 `amount`（千分比）和原样的混。`space`：颜色立方体读写的色彩空间（出画的那个）。
    static func graded(_ image: CIImage, _ lut: CubeLUT, amount: Int, space: CGColorSpace) -> CIImage {
        guard amount > 0 else { return image }
        let full = image.applyingFilter("CIColorCubeWithColorSpace", parameters: [
            "inputCubeDimension": lut.size, "inputCubeData": lut.data, "inputColorSpace": space,
        ])
        return mix(image, full, Double(min(amount, 1000)) / 1000)
    }
}
