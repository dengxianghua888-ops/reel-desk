// 取画面：时间线某处合成后的一帧，长边缩到不超过给定像素，编码成 JPEG 或 PNG。
// 给 Agent 的「看一眼」工具（Agent 模块的 FrameProvider，由界面线在应用里接上）和封面帧用。
// 不挂播放器：每次按传进来的文档组装（打开过的素材走缓存），用 AVAssetImageGenerator 精确取那一帧；走合成器时挂
// 同一份视频合成（标题、摆放都是合成器画的，和预览、导出一样）。
import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import ImageIO
import Kernel

public struct FrameSnapshot: Sendable, Equatable {
    /// 编码好的图片。
    public let data: Data
    /// "image/jpeg" 或 "image/png"。
    public let mimeType: String
    public let width: Int
    public let height: Int
}

public enum ImageFormat: Sendable, Equatable {
    case jpeg(quality: Double)
    case png
}

public final class FrameGrabber: Sendable {
    private let builder: CompositionBuilder

    /// `catalog` 可以和组装、预览、导出共用。
    public init(catalog: SourceCatalog = SourceCatalog()) {
        builder = CompositionBuilder(catalog: catalog)
    }

    /// 文档 `doc` 在时间线 `time` 处的一帧（超出时间线就取最后一帧）。空档处是黑场。
    public func frame(_ doc: Document, at time: Ticks, maxDimension: Int,
                      format: ImageFormat = .jpeg(quality: 0.8)) async throws -> FrameSnapshot {
        let timeline = try await builder.build(doc)
        guard timeline.duration > 0 else { throw MediaError.invalid("时间线是空的") }
        let at = MediaTime.cmTime(min(max(time, 0), timeline.duration - 1))
        let generator = AVAssetImageGenerator(asset: timeline.composition)
        generator.videoComposition = timeline.videoComposition
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        if maxDimension > 0 { generator.maximumSize = CGSize(width: maxDimension, height: maxDimension) }
        let image: CGImage
        do {
            image = try await generator.image(at: at).image
        } catch {
            // 单轨直读时没有画面的地方（空档、纯音频片段）系统取不出帧：给黑场，尺寸照时间线画面的比例。
            let canvas = timeline.renderSize.width > 0 ? timeline.renderSize : CGSize(width: 1920, height: 1080)
            guard let black = blackImage(fitting: canvas, maxDimension: maxDimension) else {
                throw MediaError.failed("取不出 \(MediaTime.seconds(time)) 秒处的画面：\(error.localizedDescription)")
            }
            image = black
        }
        guard let data = encodeImage(image, format: format) else { throw MediaError.failed("画面编码失败") }
        let mime = if case .png = format { "image/png" } else { "image/jpeg" }
        return FrameSnapshot(data: data, mimeType: mime, width: image.width, height: image.height)
    }
}

/// 缩进 maxDimension 的黑图。
func blackImage(fitting size: CGSize, maxDimension: Int) -> CGImage? {
    guard size.width > 0, size.height > 0 else { return nil }
    let s = maxDimension > 0 ? min(1, CGFloat(maxDimension) / max(size.width, size.height)) : 1
    let w = max(1, Int((size.width * s).rounded())), h = max(1, Int((size.height * s).rounded()))
    guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
    ctx.setFillColor(CGColor(gray: 0, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    return ctx.makeImage()
}

/// CGImage 编码成 JPEG 或 PNG。
func encodeImage(_ image: CGImage, format: ImageFormat) -> Data? {
    let data = NSMutableData()
    let type: CFString
    var props: [CFString: Any] = [:]
    switch format {
    case .jpeg(let quality):
        type = "public.jpeg" as CFString
        props[kCGImageDestinationLossyCompressionQuality] = quality
    case .png:
        type = "public.png" as CFString
    }
    guard let dest = CGImageDestinationCreateWithData(data, type, 1, nil) else { return nil }
    CGImageDestinationAddImage(dest, image, props as CFDictionary)
    return CGImageDestinationFinalize(dest) ? data as Data : nil
}
