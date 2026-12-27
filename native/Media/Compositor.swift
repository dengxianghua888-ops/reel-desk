// 合成器：AVVideoCompositing，Core Image 跑在 Metal 上（验证四）。预览（AVPlayer）、导出（合成读出口）、取画面
// （AVAssetImageGenerator）都挂同一份合成描述（CompositionBuilder 建），画面都由这里出，三处长得一样。
//
// - 指令按各层起止切时间段，每段带这一段要画的层，从下往上（轨道先后，后面的轨道在上面）。合成器不记状态，每帧只按
//   「指令 + 合成时间」算画面。
// - 每层按画布摆：素材（视频、静图）转正后等比放进画布、居中（缩放 1000），标题按字号画成图（TitleArt），这是「片段画面」；
//   几种层走同一条（`dress`）：LUT → 缩好 → 模糊 → 蒙版 → 不透明度 → 绕中心转、挪到位置上（有关键帧的按素材时间取
//   `Clip.value`，插值只在内核一处）。底是黑的。只平移的层对齐整像素，不重采样。
// - 转场窗口里，那条轨道的一层是本片，带着从哪一层过渡进来（前片，淡入时没有）和窗口：前片、本片各自摆好叠在下面几层
//   上，再按进度合起来（Blends.swift）。前片本身也可能在淡入（淡入撞上下一个切点的窗口），一样递归地画。
// - 这一刻只有一层、不在转场里、摆出来正好铺满画布、不透明、没有 LUT、模糊和蒙版、没有标题时，原样交出源帧：逐帧
//   一致，10 位、HDR 原样。
// - 色彩：系统先把源帧转进合成的色彩（CompositionBuilder 照 RenderLayout.canvasColor 设），读、写用同一个色彩空间，
//   没被盖住的地方转一圈回到原值；字是 sRGB，按出画的色彩空间换算（SDR 的字放进 HLG 画面不发灰也不刺眼）。
// - 合成在自己的串行队列上做，每帧包一个自动释放池（验证四：不包时 4K 读出内存涨到 2.6 GB）。
import AVFoundation
import CoreImage
import CoreVideo
import Foundation
import Kernel
import Metal

/// 合成里的一层。
struct CanvasLayer: @unchecked Sendable {
    enum Content {
        /// 合成视频轨 `track` 上这个片段的画面；`transform` 是素材的旋转（平移已归正）。
        case video(track: CMPersistentTrackID, transform: CGAffineTransform)
        case title(TitleArtwork)
        case still(StillArtwork)
    }

    let clip: Clip
    let content: Content
    /// 片段套的 LUT（强度不是 0 时组装才读）。
    var lut: CubeLUT?
    /// 这一截在转场窗口里：从哪一层过渡进来。
    var blend: Blend?

    /// 这一层和它过渡进来时要读的层（前片，前片的前片……）都在读哪几条合成轨。
    var tracks: [CMPersistentTrackID] {
        var out: [CMPersistentTrackID] = []
        if case .video(let track, _) = content { out.append(track) }
        return out + (blend?.from?.tracks ?? [])
    }
}

/// 转场窗口里，一层从哪一层过渡进来。
final class Blend: @unchecked Sendable {
    /// 出去的那层（前片）；nil 是淡入，从下面几层过渡进来。
    let from: CanvasLayer?
    let kind: Transition.Kind
    /// 窗口，合成时间。
    let window: CMTimeRange

    init(from: CanvasLayer?, kind: Transition.Kind, window: CMTimeRange) {
        self.from = from
        self.kind = kind
        self.window = window
    }

    /// 时刻 t 的进度，0…1。
    func progress(at t: CMTime) -> Double {
        let d = window.duration.seconds
        return d > 0 ? min(1, max(0, (t - window.start).seconds / d)) : 1
    }
}

/// 一段时间里的合成指令。
final class CanvasInstruction: NSObject, AVVideoCompositionInstructionProtocol, @unchecked Sendable {
    let timeRange: CMTimeRange
    let enablePostProcessing = false
    /// 有关键帧时同样的源帧在不同时刻画出来不一样；合成路线也要每个格点一帧。
    let containsTweening = true
    let requiredSourceTrackIDs: [NSValue]?
    let passthroughTrackID = kCMPersistentTrackID_Invalid
    /// 从下往上。
    let layers: [CanvasLayer]
    /// 出画的色彩标记（RenderLayout.canvasColor）和它的色彩空间。
    let color: ColorTags
    let space: CGColorSpace
    /// 画布大小；nil 是出画多大画布就多大。
    let canvas: CGSize?

    init(timeRange: CMTimeRange, layers: [CanvasLayer], color: ColorTags, canvas: CGSize? = nil) {
        self.timeRange = timeRange
        self.layers = layers
        self.color = color
        self.canvas = canvas
        space = CVImageBufferCreateColorSpaceFromAttachments(CanvasRender.attachments(color) as CFDictionary)?.takeRetainedValue()
            ?? CGColorSpace(name: CGColorSpace.itur_709)!
        var seen: Set<CMPersistentTrackID> = []
        requiredSourceTrackIDs = layers.flatMap(\.tracks).filter { seen.insert($0).inserted }.map { NSNumber(value: $0) }
    }
}

/// 8 位出画（4:2:0 视频范围）。10 位的时间线用 `CanvasCompositor10`。
class CanvasCompositor: NSObject, AVVideoCompositing, @unchecked Sendable {
    class var pixelFormat: OSType { kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange }
    class var otherFormat: OSType { kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange }

    let queue = DispatchQueue(label: "media.canvas", qos: .userInitiated)
    private let lock = NSLock()
    private var generation = 0
    /// 出画比画布小时（`shrunk`）用，只在合成队列上碰。画布大的底稿只有两张，轮着画：一张交给 GPU 缩，接着在另一张上画
    /// 下一帧（堵着等缩完，标题盖满全片时导出慢两成多）；轮到的那张还没缩完才等它。
    private var drafts: [(image: CVPixelBuffer, shrinking: FrameScaler.Pending?)] = []
    var scaler: FrameScaler?
    /// 等 GPU 缩完，照先后交帧。
    private let handover = DispatchQueue(label: "media.canvas.shrunk", qos: .userInitiated, autoreleaseFrequency: .workItem)

    /// 源帧要和出画同一种格式：能原样交出去。
    var sourcePixelBufferAttributes: [String: any Sendable]? {
        [kCVPixelBufferPixelFormatTypeKey as String: [Self.pixelFormat, Self.otherFormat],
         kCVPixelBufferIOSurfacePropertiesKey as String: [String: any Sendable](),
         kCVPixelBufferMetalCompatibilityKey as String: true]
    }

    var requiredPixelBufferAttributesForRenderContext: [String: any Sendable] {
        [kCVPixelBufferPixelFormatTypeKey as String: Self.pixelFormat,
         kCVPixelBufferIOSurfacePropertiesKey as String: [String: any Sendable](),
         kCVPixelBufferMetalCompatibilityKey as String: true]
    }

    var supportsWideColorSourceFrames: Bool { true }
    var supportsHDRSourceFrames: Bool { true }

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        let ticket = lock.withLock { generation }
        let job = Job(request: request)
        queue.async { [self] in
            autoreleasepool {
                let request = job.request
                guard lock.withLock({ ticket == generation }) else { return request.finishCancelledRequest() }
                guard let ins = request.videoCompositionInstruction as? CanvasInstruction else {
                    return request.finish(with: MediaError.failed("合成指令不是画布指令"))
                }
                do {
                    let size = request.renderContext.size, canvas = ins.canvas ?? size
                    let frame = try CanvasRender.frame(ins, at: request.compositionTime, size: canvas,
                                                       format: Self.pixelFormat,
                                                       source: { request.sourceFrame(byTrackID: $0) },
                                                       newBuffer: { canvas == size ? request.renderContext.newPixelBuffer() : blank(canvas) })
                    guard canvas != size else { return request.finish(withComposedVideoFrame: frame) }
                    let shrunk = try shrink(frame, to: size)
                    handover.async {
                        do { job.request.finish(withComposedVideoFrame: try shrunk.wait()) } catch { job.request.finish(with: error) }
                    }
                } catch {
                    request.finish(with: error)
                }
            }
        }
    }

    private func blank(_ canvas: CGSize) -> CVPixelBuffer? {
        if drafts.count == 2 {
            drafts.swapAt(0, 1)
            _ = try? drafts[1].shrinking?.wait()
            return drafts[1].image
        }
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, Int(canvas.width), Int(canvas.height), Self.pixelFormat,
                            requiredPixelBufferAttributesForRenderContext as CFDictionary, &made)
        if let made { drafts.append((made, nil)) }
        return made
    }

    private func shrink(_ frame: CVPixelBuffer, to size: CGSize) throws -> FrameScaler.Pending {
        scaler = scaler ?? FrameScaler(width: Int(size.width), height: Int(size.height))
        guard let scaler else { throw MediaError.failed("合成器没有 GPU，缩不了画面") }
        let pending = try scaler.submit(frame)
        if let last = drafts.indices.last, drafts[last].image === frame { drafts[last].shrinking = pending }
        return pending
    }

    /// 定位、换播放项时系统叫这个：已经排上队还没画的都按取消交回。
    func cancelAllPendingVideoCompositionRequests() {
        lock.withLock { generation += 1 }
    }

    /// 请求交给合成队列（系统保证请求可以跨线程完成）。
    private struct Job: @unchecked Sendable {
        let request: AVAsynchronousVideoCompositionRequest
    }
}

/// 10 位出画（4:2:0 视频范围），HDR 时间线用。
final class CanvasCompositor10: CanvasCompositor, @unchecked Sendable {
    override class var pixelFormat: OSType { kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange }
    override class var otherFormat: OSType { kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange }
}

extension AVVideoComposition {
    /// 同一份画面，照旧按画布画，合成器缩到 `size` 再交出来（重编码用）。读出口会先合成好七八帧压着等人取，
    /// 4K 10 位一帧 24 MB，缩到 1080p 是 6 MB。
    func shrunk(to size: CGSize) -> AVVideoComposition {
        AVVideoComposition(configuration: .init(
            colorPrimaries: colorPrimaries, colorTransferFunction: colorTransferFunction, colorYCbCrMatrix: colorYCbCrMatrix,
            customVideoCompositorClass: customVideoCompositorClass, frameDuration: frameDuration, instructions: instructions,
            renderSize: size))
    }
}

/// 画一帧。和系统的请求对象分开，快测可以直接调。
enum CanvasRender {
    /// Core Image 上下文创建很贵，整个进程共用一个（可以多线程同时用）。
    static let context: CIContext = {
        let options: [CIContextOption: Any] = [.cacheIntermediates: false, .name: "canvas"]
        return MTLCreateSystemDefaultDevice().map { CIContext(mtlDevice: $0, options: options) } ?? CIContext(options: options)
    }()

    /// 一层摆好以后的样子。
    private struct Placed {
        /// 摆好、乘过不透明度。
        let image: CIImage
        let opacity: Double
        /// 原样铺满画布的源帧（能直接交出去的候选）。
        let whole: CVPixelBuffer?
    }

    /// 一层这一帧要画的：摆好的一张，或者转场里从一层（nil 是下面几层）到另一层、进度多少。
    private indirect enum Drawn {
        case plain(Placed)
        case blend(from: Drawn?, to: Drawn?, kind: Transition.Kind, progress: Double)

        /// 叠在 `base`（下面几层）上。
        func over(_ base: CIImage, canvas: CGSize) -> CIImage {
            switch self {
            case .plain(let p): return p.image.composited(over: base)
            case .blend(let from, let to, let kind, let p):
                return CanvasRender.transition(kind, from: from?.over(base, canvas: canvas) ?? base,
                                               to: to?.over(base, canvas: canvas) ?? base, progress: p, canvas: canvas)
            }
        }
    }

    static func frame(_ ins: CanvasInstruction, at time: CMTime, size: CGSize, format: OSType,
                      source: (CMPersistentTrackID) -> CVPixelBuffer?, newBuffer: () -> CVPixelBuffer?) throws -> CVPixelBuffer {
        let t = MediaTime.ticks(time) ?? MediaTime.ticks(ins.timeRange.start) ?? 0
        func draw(_ layer: CanvasLayer) throws -> Drawn? {
            let mine = try place(layer, at: t, ins, size: size, source: source).map(Drawn.plain)
            guard let blend = layer.blend else { return mine }
            return .blend(from: try blend.from.flatMap(draw), to: mine, kind: blend.kind, progress: blend.progress(at: time))
        }
        let drawn = try ins.layers.compactMap(draw)
        if drawn.count == 1, case .plain(let only) = drawn[0], only.opacity >= 1, let buffer = only.whole,
           CVPixelBufferGetPixelFormatType(buffer) == format {
            return buffer
        }
        guard let out = newBuffer() else { throw MediaError.failed("合成拿不到输出画面") }
        CVBufferSetAttachments(out, attachments(ins.color) as CFDictionary, .shouldPropagate)
        let canvas = CGRect(origin: .zero, size: size)
        var image = CIImage(color: .black).cropped(to: canvas)
        for d in drawn { image = d.over(image, canvas: size) }
        let dest = CIRenderDestination(pixelBuffer: out)
        dest.colorSpace = ins.space
        _ = try context.startTask(toRender: image.cropped(to: canvas), to: dest).waitUntilCompleted()
        return out
    }

    /// 一层这一帧摆上画布；这一刻不出画（不透明度 0、取不到帧、缩成 0）为 nil。
    private static func place(_ layer: CanvasLayer, at t: Ticks, _ ins: CanvasInstruction, size: CGSize,
                              source: (CMPersistentTrackID) -> CVPixelBuffer?) throws -> Placed? {
        let at = layer.clip.sourceTime(atTimeline: t)
        let opacity = min(1, layer.clip.value(.opacity, at: at) / 1000)
        guard opacity > 0 else { return nil }
        // 片段画面：左下角在原点，缩放 1000 时放大 `fit` 倍。素材是转正后的源帧，静图是解好、摆正的图，标题是画好的字。
        let picture: CIImage, shown: CGSize, fit: CGFloat, buffer: CVPixelBuffer?
        switch layer.content {
        case .video(let track, let transform):
            guard let frame = source(track) else { return nil }
            let image = CIImage(cvPixelBuffer: frame, options: [.colorSpace: space(of: frame, ins)])
            let (m, upright) = upright(image.extent.size, transform)
            (picture, shown, buffer) = (image.transformed(by: m), upright, m.isIdentity ? frame : nil)
            fit = min(size.width / shown.width, size.height / shown.height)
        case .title(let art):
            guard let image = art.image(for: size) else { return nil }
            (picture, shown, fit, buffer) = (image, image.extent.size, 1, nil)
        case .still(let art):
            let image = try art.image()
            (picture, shown, buffer) = (image, image.extent.size, nil)
            fit = min(size.width / shown.width, size.height / shown.height)
        }
        guard let dressed = dress(picture, size: shown, layer.clip, at: at, fit: fit, opacity: opacity, canvas: size,
                                  lut: layer.lut, space: ins.space) else { return nil }
        return Placed(image: dressed.image, opacity: opacity, whole: dressed.untouched && shown == size ? buffer : nil)
    }

    /// 存着的帧（Core Image 坐标，左下原点）转正：先翻到左上原点，套素材的旋转，再翻回来，平移归正到 (0, 0) 起。
    /// 返回变换和转正后的大小。
    static func upright(_ stored: CGSize, _ transform: CGAffineTransform) -> (CGAffineTransform, CGSize) {
        guard !transform.isIdentity else { return (.identity, stored) }
        let rect = CGRect(origin: .zero, size: stored)
        let shown = rect.applying(transform)
        let size = CGSize(width: abs(shown.width).rounded(), height: abs(shown.height).rounded())
        let m = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: stored.height)
            .concatenating(transform)
            .concatenating(CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: size.height))
        let at = rect.applying(m)
        return (m.concatenating(CGAffineTransform(translationX: -at.minX, y: -at.minY)), size)
    }

    /// 一层从片段画面（`picture`，左下角在原点、`size` 大）摆上画布，素材和标题走这同一条：LUT → 缩好 → 模糊 → 蒙版 →
    /// 不透明度 → 绕中心转、挪到位置上。Core Image 坐标。`fit`：缩放 1000 时的倍数（素材等比放进画布，标题是 1）。
    /// LUT 在缩好之前套（Blends.swift），`space` 是它读写的色彩空间。模糊和蒙版在缩好的画面上做（MaskBlur.swift），
    /// 所以跟着缩放走，花费也受画布约束。缩成 0 返回 nil。
    /// `untouched`：没套 LUT、没缩、没转、没挪，也没有模糊和蒙版（能原样交出源帧的前提之一）。
    static func dress(_ picture: CIImage, size: CGSize, _ clip: Clip, at t: Ticks, fit: CGFloat, opacity: Double,
                      canvas: CGSize, lut: CubeLUT? = nil, space: CGColorSpace? = nil) -> (image: CIImage, untouched: Bool)? {
        let s = fit * clip.value(.scale, at: t) / 1000
        guard s > 0, size.width > 0, size.height > 0 else { return nil }
        let scaled = CGSize(width: size.width * s, height: size.height * s)
        let amount = lut == nil ? 0 : clip.grade?.amount ?? 0
        var image = picture
        if let lut, amount > 0 {
            image = graded(image, lut, amount: amount, space: space ?? CGColorSpace(name: CGColorSpace.itur_709)!)
        }
        image = image.transformed(by: CGAffineTransform(scaleX: s, y: s))
        if let blur = clip.blur { image = blurred(image, blur, size: scaled) }
        if let mask = clip.mask { image = masked(image, mask, size: scaled) }
        if opacity < 1 {
            image = image.applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: opacity)])
        }
        let x = clip.value(.x, at: t) / 1000 * canvas.width
        let y = canvas.height - clip.value(.y, at: t) / 1000 * canvas.height   // 内核是左上原点
        let angle = -clip.value(.rotation, at: t) / 10 * .pi / 180                // 内核顺时针为正
        var m = CGAffineTransform(translationX: -scaled.width / 2, y: -scaled.height / 2)
            .concatenating(CGAffineTransform(rotationAngle: angle))
            .concatenating(CGAffineTransform(translationX: x, y: y))
        if angle == 0, s == 1 { (m.tx, m.ty) = (m.tx.rounded(), m.ty.rounded()) }   // 只平移的对齐整像素，不重采样
        return (image.transformed(by: m), amount == 0 && s == 1 && m.isIdentity && clip.blur == nil && clip.mask == nil)
    }

    static func attachments(_ color: ColorTags) -> [String: Any] {
        var a: [String: Any] = [:]
        a[kCVImageBufferColorPrimariesKey as String] = color.primaries
        a[kCVImageBufferTransferFunctionKey as String] = color.transfer
        a[kCVImageBufferYCbCrMatrixKey as String] = color.matrix
        return a
    }

    /// 源帧按什么色彩空间读：标记和出画的一样（系统已经转进来了）就用出画的那个，读、写同一个空间，没盖住的地方转一圈
    /// 回到原值（帧上另挂的 ICC 描述和按标记算出来的不完全一样，混用会让饱和色偏一点）；不一样的按它自己的标记。
    static func space(of buffer: CVPixelBuffer, _ ins: CanvasInstruction) -> CGColorSpace {
        func tag(_ key: CFString) -> String? { CVBufferCopyAttachment(buffer, key, nil) as? String }
        let tags = ColorTags(primaries: tag(kCVImageBufferColorPrimariesKey), transfer: tag(kCVImageBufferTransferFunctionKey),
                             matrix: tag(kCVImageBufferYCbCrMatrixKey))
        if tags == ins.color { return ins.space }
        return CVBufferCopyAttachments(buffer, .shouldPropagate)
            .flatMap { CVImageBufferCreateColorSpaceFromAttachments($0)?.takeRetainedValue() } ?? ins.space
    }
}

/// 一条标题的图，按画面大小画一次留着（画面大小变了重画）。几条指令共用一个。
final class TitleArtwork: @unchecked Sendable {
    let title: Title
    private let lock = NSLock()
    private var made: (size: CGSize, image: CIImage?)?

    init(_ title: Title) {
        self.title = title
    }

    func image(for frame: CGSize) -> CIImage? {
        lock.withLock {
            if let made, made.size == frame { return made.image }
            let image = TitleArt.render(title, frame: frame).map { CIImage(cgImage: $0) }
            made = (frame, image)
            return image
        }
    }
}
