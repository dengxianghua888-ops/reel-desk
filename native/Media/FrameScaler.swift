// 重编码前先用 GPU 把画面缩到成片尺寸，再交给编码器。编码器内部缩放很慢：10 分钟 4K HLG 缩到 1080p，
// 内部缩只有约 265 帧/秒，先缩好再送能到约 400 帧/秒（编码器本身的上限）。
// 只处理解码出口给的 4:2:0 双平面（8 位、10 位）：亮度、色度两个平面各缩一次，像素值不经过色彩换算，
// 色彩标记原样带过去，所以 10 位、HLG 不变。缩一半及以内用双线性（正好一半时等于 2×2 平均），缩得更多用 Lanczos 防锯齿。
// 用法：`submit` 交出 GPU 活马上返回，等下一帧解码的同时 GPU 在缩；要用时 `await` 拿结果。
import CoreVideo
import Metal
import MetalPerformanceShaders

final class FrameScaler {
    let width: Int
    let height: Int
    let queue: MTLCommandQueue
    private let cache: CVMetalTextureCache
    private let bilinear: MPSImageBilinearScale
    private let lanczos: MPSImageLanczosScale
    private var pools: [OSType: CVPixelBufferPool] = [:]

    /// 没有 GPU 时返回 nil，调用方照旧让编码器自己缩。
    init?(width: Int, height: Int) {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return nil }
        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(nil, nil, device, nil, &cache) == kCVReturnSuccess, let cache else { return nil }
        self.width = width
        self.height = height
        self.queue = queue
        self.cache = cache
        bilinear = MPSImageBilinearScale(device: device)
        lanczos = MPSImageLanczosScale(device: device)
    }

    /// 交给 GPU 的一帧。拿着源帧和纹理，直到缩完。输出缓冲是新从池里取的，只经这里交出去一次，
    /// 所以可以跨出解码样本的作用域（标成 Sendable）。
    struct Pending: @unchecked Sendable {
        fileprivate let buffer: MTLCommandBuffer?
        fileprivate let output: CVPixelBuffer
        fileprivate let keep: [CVMetalTexture]

        func image() async throws -> CVPixelBuffer {
            await buffer?.completed()
            return try finished()
        }

        /// 同 `image`，堵着等（合成器在交帧的队列上用）。
        func wait() throws -> CVPixelBuffer { buffer?.waitUntilCompleted(); return try finished() }

        private func finished() throws -> CVPixelBuffer {
            guard let buffer else { return output }
            guard buffer.status == .completed else {
                throw MediaError.failed("GPU 缩放失败：\(buffer.error?.localizedDescription ?? "状态 \(buffer.status.rawValue)")")
            }
            withExtendedLifetime(keep) {}
            return output
        }
    }

    /// 已经是成片尺寸的帧原样交回，不过 GPU。
    func submit(_ frame: CVPixelBuffer) throws -> Pending {
        let w = CVPixelBufferGetWidth(frame), h = CVPixelBufferGetHeight(frame)
        if w == width, h == height { return Pending(buffer: nil, output: frame, keep: []) }
        let format = CVPixelBufferGetPixelFormatType(frame)
        let planes: [MTLPixelFormat]
        switch format {
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange: planes = [.r16Unorm, .rg16Unorm]
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange: planes = [.r8Unorm, .rg8Unorm]
        default: throw MediaError.unsupported("GPU 缩放不认像素格式 \(MediaProbe.fourCC(format))")
        }
        let output = try makeOutput(format)
        guard let buffer = queue.makeCommandBuffer() else { throw MediaError.failed("GPU 缩放：建命令缓冲失败") }
        let filter: MPSImageScale = max(Double(w) / Double(width), Double(h) / Double(height)) > 2.01 ? lanczos : bilinear
        var keep: [CVMetalTexture] = []
        for (plane, pixel) in planes.enumerated() {
            let src = try texture(frame, plane: plane, format: pixel), dst = try texture(output, plane: plane, format: pixel)
            keep += [src, dst]
            guard let s = CVMetalTextureGetTexture(src), let d = CVMetalTextureGetTexture(dst) else {
                throw MediaError.failed("GPU 缩放：取纹理失败")
            }
            filter.encode(commandBuffer: buffer, sourceTexture: s, destinationTexture: d)
        }
        if let tags = CVBufferCopyAttachments(frame, .shouldPropagate) { CVBufferSetAttachments(output, tags, .shouldPropagate) }
        buffer.commit()
        return Pending(buffer: buffer, output: output, keep: keep)
    }

    private func makeOutput(_ format: OSType) throws -> CVPixelBuffer {
        if pools[format] == nil {
            let attrs: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: format, kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
                kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](), kCVPixelBufferMetalCompatibilityKey: true,
            ]
            var pool: CVPixelBufferPool?
            guard CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool) == kCVReturnSuccess else {
                throw MediaError.failed("GPU 缩放：建缓冲池失败")
            }
            pools[format] = pool
        }
        var made: CVPixelBuffer?
        guard let pool = pools[format], CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made) == kCVReturnSuccess,
              let made else { throw MediaError.failed("GPU 缩放：取输出缓冲失败") }
        return made
    }

    private func texture(_ image: CVPixelBuffer, plane: Int, format: MTLPixelFormat) throws -> CVMetalTexture {
        var made: CVMetalTexture?
        let r = CVMetalTextureCacheCreateTextureFromImage(nil, cache, image, nil, format,
                                                          CVPixelBufferGetWidthOfPlane(image, plane),
                                                          CVPixelBufferGetHeightOfPlane(image, plane), plane, &made)
        guard r == kCVReturnSuccess, let made else { throw MediaError.failed("GPU 缩放：帧转纹理失败（\(r)）") }
        return made
    }
}
