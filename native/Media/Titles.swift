// 文字片段（标题）的图：按 Clip.title 画字。字号是画面高 1080 时的像素，别的画面高按比例缩放；白字带一圈柔和的黑影，
// 长了按画宽 90% 折行、居中。摆在哪（文字中心在片段的 transform.x、y，千分之一画宽、画高，左上角原点）、缩放、旋转、
// 不透明度由合成器照片段的变换摆（Compositor.swift），预览、导出、取画面同一张图、同一段代码。
import CoreGraphics
import CoreText
import Foundation
import Kernel

enum TitleArt {
    /// 画法的版本：字体、描边、阴影、位置的算法改了就加一。渲染缓存里带标题的段，键里有它（旧画法的缓存不再命中）。
    static let version = 1

    /// 字号（像素）：画面高 1080 时是 `title.size`。
    static func fontSize(_ title: Title, frameHeight: CGFloat) -> CGFloat {
        max(1, CGFloat(title.size) * frameHeight / 1080)
    }

    /// 把一条标题画成 `frame` 大小画面上用的图（sRGB，8 位，带透明）。画面太小或字是空的返回 nil。
    static func render(_ title: Title, frame: CGSize) -> CGImage? {
        guard frame.width >= 2, frame.height >= 2, !title.text.isEmpty else { return nil }
        let size = fontSize(title, frameHeight: frame.height)
        let font = CTFontCreateUIFontForLanguage(.emphasizedSystem, size, nil)
            ?? CTFontCreateWithName("Helvetica-Bold" as CFString, size, nil)
        var center = CTTextAlignment.center
        let paragraph = withUnsafeBytes(of: &center) { raw in
            var setting = CTParagraphStyleSetting(spec: .alignment, valueSize: raw.count, value: raw.baseAddress!)
            return CTParagraphStyleCreate(&setting, 1)
        }
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 1, green: 1, blue: 1, alpha: 1),
            NSAttributedString.Key(kCTParagraphStyleAttributeName as String): paragraph,
        ]
        let setter = CTFramesetterCreateWithAttributedString(NSAttributedString(string: title.text, attributes: attributes))
        let fit = CTFramesetterSuggestFrameSizeWithConstraints(
            setter, CFRange(), nil, CGSize(width: frame.width * 0.9, height: .greatestFiniteMagnitude), nil)
        let pad = ceil(size * 0.25)   // 给影子留地方
        let textBox = CGRect(x: pad, y: pad, width: ceil(fit.width), height: ceil(fit.height))
        let w = Int(textBox.width + 2 * pad), h = Int(textBox.height + 2 * pad)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                      | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        ctx.setShadow(offset: .zero, blur: size * 0.12, color: CGColor(gray: 0, alpha: 0.8))
        CTFrameDraw(CTFramesetterCreateFrame(setter, CFRange(), CGPath(rect: textBox, transform: nil), nil), ctx)
        return ctx.makeImage()
    }
}
