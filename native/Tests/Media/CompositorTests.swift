// 合成器：不透明度恒为 0 的片段不出画、声音照常；SDR 片段按 BT.2408 放进 HLG 时间线；按画布摆（位置、缩放、旋转、不透明度）。
import AVFoundation
import CoreGraphics
import Foundation
import Kernel
@testable import Media
import Testing

extension MediaTests {
    @Suite(.serialized) struct CompositorTests {
        /// 不透明度恒为 0 的片段（K-14a 放拆出来的声音）：不进视频轨、指令里没有它的层；声音还在。
        /// 只有它在另一条轨上时照样单轨直读；别的片段要合成时，它那段是黑场。
        @Test func transparentClipKeepsSoundButNoPicture() async throws {
            let edit = try await Sample.edit.url()
            let hidden = Clip(id: "s", asset: "e", sourceIn: ticks(2.5), sourceOut: ticks(4.5), start: ticks(0.5),
                              transform: Transform(opacity: 0))
            for moved in [false, true] {
                var doc = try await document([("v1", "a", "e", 0, 1, 0)], assets: ["e": edit], titles: [("v2", hidden)])
                if moved { doc = try await document([], assets: ["e": edit], titles: [("v1", Self.clip("a", scale: 800)), ("v2", hidden)]) }
                let tl = try await CompositionBuilder().build(doc)
                #expect(tl.duration == ticks(2.5))
                let video = try await tl.composition.loadTracks(withMediaType: .video)
                let audio = try await tl.composition.loadTracks(withMediaType: .audio)
                #expect(audio.count == 2)
                if moved {
                    let ins = try #require(tl.videoComposition).instructions.compactMap { $0 as? CanvasInstruction }
                    #expect(video.count == 2)   // v1 和底轨
                    #expect(ins.map { $0.layers.map(\.clip.id) } == [["a"], []])   // 0–1、1–2.5：拆出来的那条不是层
                } else {
                    #expect(tl.videoComposition == nil && video.count == 1)
                }
                // 1.2–2.4 秒只有拆出来的声音（源片 3.2–4.4 秒的正弦）。
                let pcm = try await decodeAudio(tl.composition, mix: tl.audioMix, start: 1.2, end: 2.4)
                let rms = (pcm.reduce(0) { $0 + Double($1 * $1) } / Double(max(pcm.count, 1))).squareRoot()
                #expect(pcm.count > 40_000 && rms > 0.05, "\(pcm.count) 个采样，均方根 \(rms)")
            }
        }

        /// SDR 片段（640×360，没标色彩）放进 HLG 时间线（领头的 320×180 HLG 定了画布）：成片 10 位、标 HLG，SDR 那段
        /// 等比缩进画布，系统按 BT.2408 转进来（SDR 参考白放在 HLG 信号 75%，原色从 BT.709 换到 BT.2020），不发灰也不过曝。
        /// 拿样片的六条纯色竖条比：按码值原样贴过来（没转换）或者参考白放到 100%（过曝），黄条差 30 以上。
        @Test func sdrClipInHLGTimeline() async throws {
            let hlg = try await Sample.hlg.url(), edit = try await Sample.edit.url()
            let doc = try await document([("v1", "h", "h", 0, 1, 0), ("v1", "e", "e", 0.5, 1.5, 1)], assets: ["h": hlg, "e": edit])
            let out = try Env.scratch("sdr-in-hlg").appendingPathComponent("mixed.mov")
            defer { try? FileManager.default.removeItem(at: out.deletingLastPathComponent()) }
            let r = try await Exporter().export(doc, to: out)
            #expect(r.path == .transcode && r.duration == 2 * second)
            let track = try #require(try await AVURLAsset(url: out).loadTracks(withMediaType: .video).first)
            let fd = try #require(try await track.load(.formatDescriptions).first)
            #expect(ColorTags(fd).transfer == AVVideoTransferFunction_ITU_R_2100_HLG && RenderLayout.depth(fd) == 10)
            // 成片 1.52 秒（25 帧的格点）是源片 1.02 秒那帧，缩一半。竖条从左到右红、绿、黄、蓝、品红、青，各宽 1/6。
            let got = try await luma(out, at: 1.52)
            #expect(got.width == 320 && got.height == 180)
            let bars: [(Double, Double, Double)] = [(1, 0, 0), (0, 1, 0), (1, 1, 0), (0, 0, 1), (1, 0, 1), (0, 1, 1)]
            var diffs: [Double] = []
            for (k, bar) in bars.enumerated() {
                var sum = 0
                for y in 46..<56 { for x in 0..<10 { sum += Int(got.pixels[y * 320 + 22 + k * 53 + x]) } }
                diffs.append(abs(Double(sum) / 100 - Self.hlgLuma(bar)))
            }
            let mean = diffs.reduce(0, +) / Double(diffs.count)
            print("合成器：SDR 进 HLG，六条和 BT.2408 换算差 \(diffs.map { Int($0.rounded()) })")
            #expect(diffs.allSatisfy { $0 < 8 } && mean < 4, "六条和 BT.2408 换算差 \(diffs.map { Int($0.rounded()) })")
        }

        /// BT.709 的 R'G'B'（0–1）按 BT.2408 放进 HLG（参考白在信号 75%），BT.2020 系数算亮度，8 位窄幅码值。
        static func hlgLuma(_ rgb: (Double, Double, Double)) -> Double {
            let (a, b, c) = (0.17883277, 0.28466892, 0.55991073)
            let white = (exp((0.75 - c) / a) + b) / 12
            let m = [[0.6274, 0.3293, 0.0433], [0.0691, 0.9195, 0.0114], [0.0164, 0.0880, 0.8956]]   // BT.2087：709 → 2020（线性）
            let linear = [rgb.0, rgb.1, rgb.2].map { $0 <= 0.081 ? $0 / 4.5 : pow(($0 + 0.099) / 1.099, 1 / 0.45) }
            let e = m.map { row in zip(row, linear).reduce(0) { $0 + $1.0 * $1.1 } * white }
                .map { $0 <= 1.0 / 12 ? (3 * $0).squareRoot() : a * log(12 * $0 - b) + c }
            return 16 + 219 * (0.2627 * e[0] + 0.678 * e[1] + 0.0593 * e[2])
        }

        /// 按画布摆：缩到一半放在左上四分之一；转 90 度（顺时针）；半透明。和单轨直读的同一帧比。
        @Test func layersArePlacedOnTheCanvas() async throws {
            let edit = try await Sample.edit.url()
            let grabber = FrameGrabber()
            let size = CGSize(width: 640, height: 360)
            func grab(_ clip: Clip) async throws -> [UInt8] {
                let doc = try await document([], assets: ["e": edit], titles: [("v1", clip)])
                return try gray(try await grabber.frame(doc, at: ticks(0.2), maxDimension: 640, format: .png).data, size: size)
            }
            let plain = try await grab(Self.clip("a"))
            let small = try await grab(Self.clip("a", x: 250, y: 250, scale: 500))
            var shrunk = [UInt8](repeating: 0, count: 320 * 180)
            for y in 0..<180 { for x in 0..<320 { shrunk[y * 320 + x] = small[y * 640 + x] } }
            let d = blockDiff((shrunk, 320, 180), halved((plain, 640, 360)), block: 10)
            print("合成器：缩一半块均值差 \(d)")
            #expect(d < 3, "左上四分之一和原画缩一半差 \(d)")   // 实测 1.0
            #expect(meanDiff(small, [UInt8](repeating: 0, count: 640 * 360), in: CGRect(x: 330, y: 0, width: 310, height: 360),
                             width: 640) < 1)   // 右半边是黑底
            // 顺时针转 90 度：画布 (320+u, 180+v) 是原画 (320+v, 180−u)。
            let turned = try await grab(Self.clip("a", rotation: 900))
            var sum = 0, n = 0
            for v in -170..<170 {
                for u in -170..<170 {
                    sum += abs(Int(turned[(180 + v) * 640 + 320 + u]) - Int(plain[(180 - u) * 640 + 320 + v]))
                    n += 1
                }
            }
            print("合成器：转 90 度平均差 \(Double(sum) / Double(n))")   // 实测 1.8
            #expect(Double(sum) / Double(n) < 4, "转 90 度后对不上：\(Double(sum) / Double(n))")
            let faded = try await grab(Self.clip("a", opacity: 500))
            let a = faded.reduce(0) { $0 + Int($1) }, b = plain.reduce(0) { $0 + Int($1) }
            print("合成器：半透明亮度是原画的 \(Double(a) / Double(b))")
            // Core Image 在线性光里混合：一半不透明度，码值约是原画的 0.5^(1/2.2) ≈ 0.73（实测 0.73）。
            #expect(Double(a) > 0.68 * Double(b) && Double(a) < 0.78 * Double(b), "半透明 \(a) 对原画 \(b)")
        }

        /// 重编码要缩小时，合成器交出来的就是成片大小（读出口里不压画布大的帧，压着的那些是带标题导出内存的大头），
        /// 每一帧和「按画布画好、出来再缩」逐位一样。标题在 0.1–0.4 秒，盖到直接交源帧和画标题两种。
        @Test func transcodeReadsFramesShrunkByTheCompositor() async throws {
            let hlg = try await Sample.hlg.url()
            let doc = try await document([("v1", "a", "h", 0, 0.6, 0)], assets: ["h": hlg], titles: [("v2", TitleTests.sign)])
            let tl = try await CompositionBuilder().build(doc)
            let spec = try #require(TranscodeSpec(tl.layout, options: ExportOptions(maxLongSide: 160, maxShortSide: 90), gaps: []))
            let tracks = try await tl.composition.loadTracks(withMediaType: .video)
            func frames(shrink: Bool) throws -> [CVPixelBuffer] {
                let reader = try AVAssetReader(asset: tl.composition)
                let output = try #require(transcodeOutput(tl, tracks, spec, shrink: shrink))
                reader.add(output)
                reader.startReading()
                var out: [CVPixelBuffer] = []
                while let s = output.copyNextSampleBuffer() { if let image = CMSampleBufferGetImageBuffer(s) { out.append(image) } }
                return out
            }
            let scaler = try #require(FrameScaler(width: 160, height: 90))
            let got = try frames(shrink: true), whole = try frames(shrink: false)
            #expect(got.count == 15 && whole.count == 15)
            #expect(got.allSatisfy { CVPixelBufferGetWidth($0) == 160 } && whole.allSatisfy { CVPixelBufferGetWidth($0) == 320 })
            for (k, pair) in zip(got, whole).enumerated() {
                let want = try scaler.submit(pair.1).wait()
                #expect(Self.samples(pair.0) == Self.samples(want), "第 \(k) 帧")
            }
        }

        /// 重编码时合成器把画好的底稿交给 GPU 缩就接着画下一帧，不堵着等（堵着等，标题盖满全片时导出慢两成多）。
        /// 把缩放那条 GPU 队列卡住：两帧都画完交出去时，它还一帧没缩。第三帧没有空底稿，等放行；放行以后三帧各是各的画面。
        @Test func compositorDrawsTheNextFrameWhileTheGPUShrinks() throws {
            let compositor = CanvasCompositor10(), scaler = try #require(FrameScaler(width: 160, height: 90))
            compositor.scaler = scaler
            let event = try #require(scaler.queue.device.makeSharedEvent()), gate = try #require(scaler.queue.makeCommandBuffer())
            gate.encodeWaitForEvent(event, value: 1)
            gate.commit()
            let rescue = DispatchWorkItem { event.signaledValue = 1 }   // 堵着等的写法靠它放行，不挂死
            DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: rescue)
            let requests = [200, 500, 800].map(ShrunkRequest.init)
            requests[..<2].forEach(compositor.startRequest)
            compositor.queue.sync {}
            #expect(event.signaledValue == 0, "合成器堵着等 GPU 缩完才画下一帧")
            rescue.cancel()
            let third = DispatchSemaphore(value: 0)
            compositor.startRequest(requests[2])
            compositor.queue.async { third.signal() }
            _ = third.wait(timeout: .now() + 0.3)   // 不等底稿的写法，这会儿已经把第一帧的盖掉了
            event.signaledValue = 1
            let want = try requests.map { try Self.samples($0.expected()) }
            #expect(Set(want).count == 3)
            for (k, r) in requests.enumerated() { #expect(try Self.samples(r.wait()) == want[k], "第 \(k) 帧") }
        }

        /// 交给合成器的一次请求：320×180 的画布上一条标题，横向在 `x`（千分之），出画 160×90。
        final class ShrunkRequest: AVAsynchronousVideoCompositionRequest, @unchecked Sendable {
            final class Context: AVVideoCompositionRenderContext, @unchecked Sendable {
                override var size: CGSize { CGSize(width: 160, height: 90) }
            }
            private let context = Context(), done = DispatchSemaphore(value: 0)
            private let instruction: CanvasInstruction
            private var result: Result<CVPixelBuffer, any Error>?

            init(x: Int) {
                var clip = TitleTests.sign
                clip.transform = Transform(x: x, y: 500)
                instruction = CanvasInstruction(timeRange: CMTimeRange(start: .zero, duration: CMTime(value: 1, timescale: 1)),
                                                layers: [CanvasLayer(clip: clip, content: .title(TitleArtwork(clip.title!)))],
                                                color: MaskBlurTests.color, canvas: CGSize(width: 320, height: 180))
                super.init()
            }

            override var renderContext: AVVideoCompositionRenderContext { context }
            override var compositionTime: CMTime { CMTime(value: 1, timescale: 5) }
            override var videoCompositionInstruction: any AVVideoCompositionInstructionProtocol { instruction }
            override func finish(withComposedVideoFrame frame: CVPixelBuffer) { result = .success(frame); done.signal() }
            override func finish(with error: any Error) { result = .failure(error); done.signal() }

            func wait() throws -> CVPixelBuffer { done.wait(); return try result!.get() }

            /// 单独画在一张新底稿上，另用一个缩放器缩。
            func expected() throws -> CVPixelBuffer {
                let format = CanvasCompositor10.pixelFormat
                let frame = try CanvasRender.frame(instruction, at: compositionTime, size: instruction.canvas!, format: format, source: { _ in nil },
                                                   newBuffer: { try? blackFrame(width: 320, height: 180, tenBit: true) })
                return try #require(FrameScaler(width: 160, height: 90)).submit(frame).wait()
            }
        }

        /// 10 位 4:2:0 两个平面的码值（存在 16 位的高 10 位，低 6 位是填充，不比）。
        static func samples(_ image: CVPixelBuffer) -> [UInt16] {
            CVPixelBufferLockBaseAddress(image, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
            var out: [UInt16] = []
            for p in 0..<2 {
                let base = CVPixelBufferGetBaseAddressOfPlane(image, p)!, row = CVPixelBufferGetBytesPerRowOfPlane(image, p)
                for y in 0..<CVPixelBufferGetHeightOfPlane(image, p) {   // 色度宽一半、每点两个数，一行也是「宽」个
                    for x in 0..<CVPixelBufferGetWidth(image) { out.append(base.load(fromByteOffset: y * row + 2 * x, as: UInt16.self) >> 6) }
                }
            }
            return out
        }

        /// 素材 e（Sample.edit）入点 0.5 秒、长 1 秒、放在 0 秒的片段。
        static func clip(_ id: String, x: Int = 500, y: Int = 500, scale: Int = 1000, rotation: Int = 0, opacity: Int = 1000) -> Clip {
            Clip(id: id, asset: "e", sourceIn: ticks(0.5), sourceOut: ticks(1.5), start: 0,
                 transform: Transform(x: x, y: y, scale: scale, rotation: rotation, opacity: opacity))
        }
    }
}

/// 视频 `seconds` 处那一帧解码后的亮度平面（8 位；10 位的取高 8 位）。
func luma(_ url: URL, at seconds: Double) async throws -> (pixels: [UInt8], width: Int, height: Int) {
    let asset = AVURLAsset(url: url)
    let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
    let fd = try #require(try await track.load(.formatDescriptions).first)
    let ten = RenderLayout.depth(fd) > 8
    let reader = try AVAssetReader(asset: asset)
    reader.timeRange = CMTimeRange(start: CMTime(seconds: seconds, preferredTimescale: 90_000), duration: CMTime(value: 1, timescale: 1000))
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String:
        ten ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
    reader.add(output)
    reader.startReading()
    defer { reader.cancelReading() }
    let sample = try #require(output.copyNextSampleBuffer())
    let pb = try #require(CMSampleBufferGetImageBuffer(sample))
    CVPixelBufferLockBaseAddress(pb, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    let w = CVPixelBufferGetWidthOfPlane(pb, 0), h = CVPixelBufferGetHeightOfPlane(pb, 0)
    let base = try #require(CVPixelBufferGetBaseAddressOfPlane(pb, 0)), row = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
    var pixels = [UInt8](repeating: 0, count: w * h)
    for y in 0..<h {
        for x in 0..<w {
            pixels[y * w + x] = ten ? UInt8(base.load(fromByteOffset: y * row + 2 * x, as: UInt16.self) >> 8)
                : base.load(fromByteOffset: y * row + x, as: UInt8.self)
        }
    }
    return (pixels, w, h)
}

/// 每 2×2 取平均，缩一半。
func halved(_ image: (pixels: [UInt8], width: Int, height: Int)) -> (pixels: [UInt8], width: Int, height: Int) {
    let w = image.width / 2, h = image.height / 2
    var out = [UInt8](repeating: 0, count: w * h)
    for y in 0..<h {
        for x in 0..<w {
            let p = image.pixels, i = 2 * y * image.width + 2 * x
            out[y * w + x] = UInt8((Int(p[i]) + Int(p[i + 1]) + Int(p[i + image.width]) + Int(p[i + image.width + 1]) + 2) / 4)
        }
    }
    return (out, w, h)
}

/// 两张同样大的灰度图按 `block`×`block` 的块取均值，块均值的平均绝对差（缩放的插值方法不同也比得了）。
func blockDiff(_ a: (pixels: [UInt8], width: Int, height: Int), _ b: (pixels: [UInt8], width: Int, height: Int), block: Int) -> Double {
    guard a.width == b.width, a.height == b.height else { return .infinity }
    var total = 0.0, n = 0
    for by in stride(from: 0, to: a.height - block + 1, by: block) {
        for bx in stride(from: 0, to: a.width - block + 1, by: block) {
            var sa = 0, sb = 0
            for y in by..<by + block { for x in bx..<bx + block { sa += Int(a.pixels[y * a.width + x]); sb += Int(b.pixels[y * b.width + x]) } }
            total += abs(Double(sa - sb)) / Double(block * block)
            n += 1
        }
    }
    return total / Double(max(n, 1))
}
