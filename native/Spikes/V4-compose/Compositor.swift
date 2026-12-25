// V4 验证 · 自定义合成器：一份合成描述，预览（AVPlayer）、取帧（AVAssetImageGenerator）、
// 导出（AVAssetExportSession）、读出（AVAssetReader）四条路都走这同一段代码。
// 效果：主画面 + 区域高斯模糊 + 同一条片缩到 40% 放右下角 + 文字（透明度和位置带关键帧）。
import AVFoundation
import CoreImage
import CoreText
import Metal
import QuartzCore

// MARK: - 关键帧：按合成时间线性插值

struct Key { let t: Double; let v: Double }

func evalKeys(_ keys: [Key], _ t: Double) -> Double {
    guard let first = keys.first, let last = keys.last else { return 0 }
    if t <= first.t { return first.v }
    if t >= last.t { return last.v }
    for i in 1..<keys.count where t <= keys[i].t {
        let a = keys[i - 1], b = keys[i]
        return a.v + (b.v - a.v) * (t - a.t) / (b.t - a.t)
    }
    return last.v
}

// MARK: - 合成描述里的一条指令（效果参数全部在这里，合成器本身无状态）

final class V4Instruction: NSObject, AVVideoCompositionInstructionProtocol {
    let timeRange: CMTimeRange
    let enablePostProcessing = false
    let containsTweening = true
    let requiredSourceTrackIDs: [NSValue]?
    let passthroughTrackID = kCMPersistentTrackID_Invalid

    let mainID: CMPersistentTrackID
    let overlayID: CMPersistentTrackID
    let overlayScale = 0.40                       // 缩放叠加：画布宽的 40%
    let blurRect = CGRect(x: 0.06, y: 0.30, width: 0.34, height: 0.34)  // 归一化画布坐标，原点左下
    let blurSigma = 0.008                         // 画布宽的比例：4K 约 31 像素，1080p 约 15 像素
    let fullBlur: Bool                            // 压力档：整幅模糊
    let text = "剪辑 Agent · 合成验证 V4 · 文字层"
    let textOpacity = [Key(t: 0, v: 0), Key(t: 1, v: 1)]            // 关键帧：1 秒淡入
    let textY = [Key(t: 0, v: 0.05), Key(t: 2, v: 0.10), Key(t: 6, v: 0.10)]  // 关键帧：上移

    init(timeRange: CMTimeRange, mainID: CMPersistentTrackID, overlayID: CMPersistentTrackID, fullBlur: Bool) {
        self.timeRange = timeRange
        self.mainID = mainID
        self.overlayID = overlayID
        self.fullBlur = fullBlur
        self.requiredSourceTrackIDs = [NSNumber(value: mainID), NSNumber(value: overlayID)]
    }
}

// MARK: - 统计（进程内全局，测量程序读）

struct FrameRecord {
    let ct: Double        // 合成时间（秒）
    let queued: Double    // 系统调 startRequest 的时刻
    let start: Double     // 开始渲染
    let end: Double       // finish 交付
    let gpuMs: Double     // Core Image 报的内核执行时间
}

final class Stats: @unchecked Sendable {
    static let shared = Stats()
    private let lock = NSLock()
    private var records: [FrameRecord] = []
    private var cancelled = 0
    private var failed = 0
    private var sourceInfo = ""
    private var inflight = 0        // 系统已交来、还没交付的请求数
    private var maxInflight = 0

    func reset() { lock.lock(); records.removeAll(keepingCapacity: true); cancelled = 0; failed = 0; maxInflight = inflight; lock.unlock() }
    func enter() { lock.lock(); inflight += 1; maxInflight = max(maxInflight, inflight); lock.unlock() }
    func leave() { lock.lock(); inflight -= 1; lock.unlock() }
    func add(_ r: FrameRecord) { lock.lock(); records.append(r); lock.unlock() }
    func cancel() { lock.lock(); cancelled += 1; lock.unlock() }
    func fail() { lock.lock(); failed += 1; lock.unlock() }
    func noteSource(_ s: String) { lock.lock(); if sourceInfo.isEmpty { sourceInfo = s }; lock.unlock() }
    func snapshot() -> (records: [FrameRecord], cancelled: Int, failed: Int, source: String, maxInflight: Int) {
        lock.lock(); defer { lock.unlock() }
        return (records, cancelled, failed, sourceInfo, maxInflight)
    }
}

// MARK: - 合成器

final class V4Compositor: NSObject, AVVideoCompositing, @unchecked Sendable {
    // 一个进程一份 Metal 上的 Core Image 上下文，所有合成器实例共用。
    // ciMemoryLimitMB > 0 时用 kCIContextMemoryLimit 限制 Core Image 渲染用的内存（第一次渲染前设）
    nonisolated(unsafe) static var ciMemoryLimitMB = 0
    static let ciContext: CIContext = {
        let dev = MTLCreateSystemDefaultDevice()!
        var opts: [CIContextOption: Any] = [.cacheIntermediates: false, .name: "V4"]
        // Swift 里没导出 kCIContextMemoryLimit 常量，按原始键名写
        if ciMemoryLimitMB > 0 { opts[CIContextOption(rawValue: "kCIContextMemoryLimit")] = ciMemoryLimitMB }
        return CIContext(mtlDevice: dev, options: opts)
    }()
    static let outSpace = CGColorSpace(name: CGColorSpace.itur_709)!
    private static let textLock = NSLock()
    nonisolated(unsafe) private static var textCache: [String: CIImage] = [:]

    private let queue = DispatchQueue(label: "v4.compose", qos: .userInteractive)
    private let genLock = NSLock()
    private var generation = 0

    var sourcePixelBufferAttributes: [String: any Sendable]? {
        [kCVPixelBufferPixelFormatTypeKey as String: [
            kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,   // 解码器原生的 10 位 420，交给 CI 在着色器里转
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelFormatType_32BGRA,
        ],
         kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
         kCVPixelBufferMetalCompatibilityKey as String: true]
    }

    var requiredPixelBufferAttributesForRenderContext: [String: any Sendable] {
        [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
         kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
         kCVPixelBufferMetalCompatibilityKey as String: true]
    }

    // 不声明支持 HDR / 广色域：系统先把源帧转成 Rec.709 SDR 再交给合成器（HDR 归验证二）
    var supportsWideColorSourceFrames: Bool { false }
    var supportsHDRSourceFrames: Bool { false }

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

    func startRequest(_ req: AVAsynchronousVideoCompositionRequest) {
        let queued = CACurrentMediaTime()
        Stats.shared.enter()
        genLock.lock(); let gen = generation; genLock.unlock()
        // 每帧一个自动释放池：队列一直不空闲时，Core Image 和 AVFoundation 交回的临时对象
        // （连带它们攥着的源帧和中间纹理）不会自己放掉，内存会一路涨
        queue.async { autoreleasepool { self.process(req, gen: gen, queued: queued) } }
    }

    private func process(_ req: AVAsynchronousVideoCompositionRequest, gen: Int, queued: Double) {
        defer { Stats.shared.leave() }
        genLock.lock(); let stale = gen != generation; genLock.unlock()
        if stale { req.finishCancelledRequest(); Stats.shared.cancel(); return }
        guard let ins = req.videoCompositionInstruction as? V4Instruction,
              let out = req.renderContext.newPixelBuffer() else {
            Stats.shared.fail()
            req.finish(with: NSError(domain: "V4", code: 1, userInfo: [NSLocalizedDescriptionKey: "缺指令或输出缓冲"]))
            return
        }
        let start = CACurrentMediaTime()
        do {
            let gpu = try render(req, ins, into: out)
            let end = CACurrentMediaTime()
            req.finish(withComposedVideoFrame: out)
            Stats.shared.add(FrameRecord(ct: req.compositionTime.seconds, queued: queued, start: start, end: end, gpuMs: gpu))
        } catch {
            Stats.shared.fail()
            req.finish(with: error)
        }
    }

    func cancelAllPendingVideoCompositionRequests() {
        genLock.lock(); generation += 1; genLock.unlock()
    }

    // 合成一帧。返回 GPU 内核耗时（毫秒）。
    private func render(_ req: AVAsynchronousVideoCompositionRequest, _ ins: V4Instruction,
                        into out: CVPixelBuffer) throws -> Double {
        let size = req.renderContext.size
        let canvas = CGRect(origin: .zero, size: size)
        let t = req.compositionTime.seconds
        var img = CIImage(color: .black).cropped(to: canvas)

        if let mb = req.sourceFrame(byTrackID: ins.mainID) {
            noteSourceFormat(mb)
            let src = CIImage(cvPixelBuffer: mb)
            let s = size.width / src.extent.width
            let main = src.transformed(by: CGAffineTransform(scaleX: s, y: s))
            img = main.composited(over: img)
            let blur = main.clampedToExtent().applyingGaussianBlur(sigma: ins.blurSigma * size.width)
            if ins.fullBlur {
                img = blur.cropped(to: canvas)
            } else {
                let r = CGRect(x: ins.blurRect.minX * size.width, y: ins.blurRect.minY * size.height,
                               width: ins.blurRect.width * size.width, height: ins.blurRect.height * size.height)
                img = blur.cropped(to: r).composited(over: img)
            }
        }

        if let ob = req.sourceFrame(byTrackID: ins.overlayID) {
            let src = CIImage(cvPixelBuffer: ob)
            let s = size.width * ins.overlayScale / src.extent.width
            let w = src.extent.width * s
            let margin = size.width * 0.03
            let ov = src.transformed(by: CGAffineTransform(scaleX: s, y: s)
                .concatenating(CGAffineTransform(translationX: size.width - w - margin, y: margin)))
            let edge = size.width * 0.003
            let border = CIImage(color: .white).cropped(to: ov.extent.insetBy(dx: -edge, dy: -edge))
            img = ov.composited(over: border.composited(over: img))
        }

        let text = Self.textImage(ins.text, canvas: size)
        let alpha = evalKeys(ins.textOpacity, t)
        let y = evalKeys(ins.textY, t) * size.height
        var tx = text.transformed(by: CGAffineTransform(translationX: ((size.width - text.extent.width) / 2).rounded(),
                                                         y: y.rounded()))
        if alpha < 0.999 {
            tx = tx.applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(alpha))])
        }
        if alpha > 0.001 { img = tx.composited(over: img) }

        CVBufferSetAttachment(out, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(out, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(out, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        let dest = CIRenderDestination(pixelBuffer: out)
        dest.colorSpace = Self.outSpace
        let task = try Self.ciContext.startTask(toRender: img.cropped(to: canvas), from: canvas, to: dest, at: .zero)
        let info = try task.waitUntilCompleted()
        return info.kernelExecutionTime * 1000
    }

    private func noteSourceFormat(_ pb: CVPixelBuffer) {
        let f = CVPixelBufferGetPixelFormatType(pb)
        let fourcc = String([24, 16, 8, 0].map { Character(UnicodeScalar(UInt8((f >> $0) & 0xff))) })
        let tf = CVBufferCopyAttachment(pb, kCVImageBufferTransferFunctionKey, nil) as? String ?? "?"
        let pr = CVBufferCopyAttachment(pb, kCVImageBufferColorPrimariesKey, nil) as? String ?? "?"
        Stats.shared.noteSource("\(fourcc) \(CVPixelBufferGetWidth(pb))x\(CVPixelBufferGetHeight(pb)) 传递函数=\(tf) 原色=\(pr)")
    }

    // 文字层：CoreText 排一次，按画布尺寸缓存；位置和透明度每帧按关键帧变，不重排
    static func textImage(_ s: String, canvas: CGSize) -> CIImage {
        let key = "\(s)|\(Int(canvas.width))x\(Int(canvas.height))"
        textLock.lock(); defer { textLock.unlock() }
        if let hit = textCache[key] { return hit }
        let fontSize = canvas.height * 0.06
        let font = CTFontCreateWithName("PingFangSC-Semibold" as CFString, fontSize, nil)
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 1, green: 1, blue: 1, alpha: 1),
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: attrs))
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        let width = CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
        let pad = fontSize * 0.4
        let w = Int((width + pad * 2).rounded(.up)), h = Int((ascent + descent + pad * 2).rounded(.up))
        let space = CGColorSpace(name: CGColorSpace.itur_709)!
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.5))
        ctx.addPath(CGPath(roundedRect: CGRect(x: 0, y: 0, width: w, height: h), cornerWidth: pad, cornerHeight: pad, transform: nil))
        ctx.fillPath()
        ctx.textPosition = CGPoint(x: pad, y: pad + descent)
        CTLineDraw(line, ctx)
        let img = CIImage(cgImage: ctx.makeImage()!)
        textCache[key] = img
        return img
    }
}
