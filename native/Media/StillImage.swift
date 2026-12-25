// 静图（照片、贴纸）：登记时只读文件头，画的时候才解码。
//
// - 登记（MediaInfo.init(still:)）：PNG、JPEG、HEIC，单帧，至多 6400 万像素；宽高按方向标记摆正。照原片一样只读、
//   不复制，找回和核对同视频一处（AssetLocator）。
// - 画：静图不进合成轨道，是合成指令里的一层（Compositor.swift），缩放、模糊、蒙版、关键帧、转场和视频层同一条。组装时
//   只核对原片、定解多大，不解码：时间线上图再多，组装也不多等。第一次画到它时解一次，之后每帧从 StillCache 取，不读
//   文件。预览、导出、取画面、渲染缓存共用 SourceCatalog 里的这一个缓存。
import CoreImage
import Foundation
import ImageIO
import Kernel
import UniformTypeIdentifiers

extension MediaInfo {
    /// 静图放上时间线的默认长度；片段可以拖得更长（内核不拿它卡静图的出点）。
    static let stillDuration: Ticks = 3 * TimeBase.perSecond
    static let maxStillPixels = 64_000_000

    /// 读文件头得到静图的媒体属性，不解码。
    init(still url: URL) throws {
        let name = url.lastPathComponent
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), let type = CGImageSourceGetType(source) else {
            throw MediaError.unreadable("\(name)：不是能读的图片")
        }
        guard let kind = [UTType.png, .jpeg, .heic].first(where: { $0.identifier == type as String }) else {
            throw MediaError.unsupported("\(name)：图片只支持 PNG、JPEG、HEIC")
        }
        let frames = CGImageSourceGetCount(source)
        guard frames <= 1 else { throw MediaError.unsupported("\(name)：是 \(frames) 帧的多帧图，只支持单帧的图片") }
        guard let head = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = head[kCGImagePropertyPixelWidth] as? Int, let height = head[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { throw MediaError.unreadable("\(name)：读不出图片的宽高") }
        guard width <= Self.maxStillPixels / height else {
            throw MediaError.unsupported("\(name)：图片 \(width)×\(height)，超过 6400 万像素")
        }
        let turned = (head[kCGImagePropertyOrientation] as? Int ?? 1) >= 5   // 5…8 是横竖对调的四种
        self.init(duration: Self.stillDuration, width: turned ? height : width, height: turned ? width : height,
                  frameDuration: 0, variableFrameRate: false, codec: kind.preferredFilenameExtension ?? "",
                  bitDepth: head[kCGImagePropertyDepth] as? Int ?? 8, transfer: "", primaries: "", matrix: "",
                  rotation: 0, hasAudio: false, still: true)
    }
}

/// 合成里的一张静图：核对过的原片，加这个片段要解多大。
struct StillArtwork: Sendable {
    static let maxSide = 4096

    let asset: Asset
    let url: URL
    /// 解出来的长边，像素。
    let side: Int
    let cache: StillCache

    init(_ clip: Clip, _ asset: Asset, at url: URL, canvas: CGSize, cache: StillCache) {
        (self.asset, self.url, self.cache) = (asset, url, cache)
        side = Self.side(clip, asset.media, canvas: canvas)
    }

    func image() throws -> CIImage { try cache.image(self) }

    /// 画布上最大要用到多大：等比放进画布，乘上缩放（有关键帧取最大的），不超过原图和 4096。缩放往上取到 2 的整数次幂：
    /// 拖着改缩放时不用每动一下就重解。
    static func side(_ clip: Clip, _ media: MediaInfo, canvas: CGSize) -> Int {
        let w = Double(media.width), h = Double(media.height)
        let fitted = w > 0 && h > 0 ? max(w, h) * min(canvas.width / w, canvas.height / h) : max(canvas.width, canvas.height)
        let scale = max(1, clip.keys[.scale].map(\.v).max() ?? clip.transform.scale)
        let wanted = fitted * exp2(log2(Double(scale) / 1000).rounded(.up))
        return max(1, Int(min(wanted, w > 0 && h > 0 ? max(w, h) : wanted, Double(maxSide)).rounded()))
    }

    /// 摆正、缩到 `side`、马上解完。解完再核对一次文件：组装以后被换掉的图不能顶着原来的身份进缓存。
    fileprivate func decode() throws -> CGImage {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: side,
        ]
        let image = CGImageSourceCreateWithURL(url as CFURL, nil)
            .flatMap { CGImageSourceCreateThumbnailAtIndex($0, 0, options as CFDictionary) }
        guard AssetCheck.match(asset, at: url.path) == .same else {
            throw MediaError.unreadable("素材 \(asset.id) 的原片变了：\(url.path)")
        }
        guard let image else { throw MediaError.unreadable("\(url.lastPathComponent)：图片解不出来") }
        return image
    }
}

/// 解好的静图，按素材指纹加尺寸留着，合计至多 `limit` 字节，超了先丢最久没画的（正要画的那张总留着）。
final class StillCache: @unchecked Sendable {
    let limit: Int
    private let lock = NSLock()
    private var kept: [String: (image: CIImage, bytes: Int, used: Int)] = [:]
    private var uses = 0
    private var counts = (bytes: 0, decodes: 0)

    init(limit: Int = 256 << 20) { self.limit = limit }

    /// 现在留着多少字节、一共解过几次。
    var stats: (bytes: Int, decodes: Int) { lock.withLock { counts } }

    func removeAll() {
        lock.withLock { (kept, counts.bytes) = ([:], 0) }
    }

    /// 在锁里解：同一张图几处同时要，也只解一次。
    fileprivate func image(_ still: StillArtwork) throws -> CIImage {
        try lock.withLock {
            uses += 1
            let key = "\(still.asset.fingerprint)-\(still.side)"
            if let hit = kept[key] {
                kept[key]!.used = uses
                return hit.image
            }
            let decoded = try still.decode()
            let image = CIImage(cgImage: decoded), bytes = decoded.bytesPerRow * decoded.height
            counts.decodes += 1
            while counts.bytes + bytes > limit, let old = kept.min(by: { $0.value.used < $1.value.used }) {
                kept[old.key] = nil
                counts.bytes -= old.value.bytes
            }
            kept[key] = (image, bytes, uses)
            counts.bytes += bytes
            return image
        }
    }
}
