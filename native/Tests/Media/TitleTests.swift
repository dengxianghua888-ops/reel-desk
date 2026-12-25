// 标题：组装成合成指令里的一层（走合成器）；导出后有标题的那一帧文字区域变了、别处和源片一样（含竖拍、10 位 HLG）；
// 取画面带标题；预览出的画面和取画面一样（同一个合成器）；纯剪切遇到标题改走重编码（明确要纯剪切就报错）。
import AVFoundation
import CoreGraphics
import Foundation
import Kernel
@testable import Media
import Testing

extension MediaTests {
    @Suite(.serialized) struct TitleTests {
        /// 画面正中、字号 150（1080 高时），时间线 0.1–0.4 秒。取帧时刻 0.22（有字）和 0.62（没字）在几种样片里都落在帧中间。
        static let sign = Clip(id: "t", asset: "", sourceIn: 0, sourceOut: ticks(0.3), start: ticks(0.1),
                               title: Title(text: "标题", size: 150), transform: Transform(x: 500, y: 500))

        /// 字的中间一块（两个字大约宽 0.28 画面高、高 0.14 画面高），左上角原点。
        static func textBox(_ size: CGSize) -> CGRect {
            CGRect(x: size.width / 2 - 0.1 * size.height, y: size.height / 2 - 0.04 * size.height,
                   width: 0.2 * size.height, height: 0.08 * size.height).integral
        }

        static let corner = CGRect(x: 4, y: 4, width: 24, height: 12)

        /// 标题是合成指令里的一层，在它那条轨的位置（v2 在 v1 上面）；伸出视频以后那段只有它，底轨把合成撑到时间线末尾。
        @Test func titleIsALayerOfTheCanvas() async throws {
            let edit = try await Sample.edit.url()
            let doc = try await document([("v1", "a", "e", 0, 2, 0)], assets: ["e": edit],
                                         titles: [("v2", title("t", "标题", at: 0.5, length: 2))])
            let tl = try await CompositionBuilder().build(doc)
            #expect(tl.segments.map(\.clip) == ["a"] && tl.duration == ticks(2.5))
            let vc = try #require(tl.videoComposition)
            #expect(vc.renderSize == CGSize(width: 640, height: 360) && tl.composition.duration == MediaTime.cmTime(ticks(2.5)))
            let ins = vc.instructions.compactMap { $0 as? CanvasInstruction }
            #expect(ins.map(\.timeRange) == [MediaTime.range(0, ticks(0.5)), MediaTime.range(ticks(0.5), ticks(2)),
                                             MediaTime.range(ticks(2), ticks(2.5))])
            #expect(ins.map { $0.layers.map(\.clip.id) } == [["a"], ["a", "t"], ["t"]])
            #expect(try await tl.composition.loadTracks(withMediaType: .video).count == 2)   // v1 和底轨
        }

        /// 导出：标题时段里文字区域和源片差得多、角上和源片一样；时段外整帧和源片一样。横的、竖的、10 位 HLG 各一。
        @Test(arguments: [Sample.edit, Sample.rotated, Sample.hlg])
        func exportDrawsTitleOnlyWhereAndWhenItIs(_ sample: Sample) async throws {
            let src = try await sample.url()
            let from = sample == .edit ? 0.5 : 0.0
            let out = try Env.scratch("title-export").appendingPathComponent("title.mov")
            defer { try? FileManager.default.removeItem(at: out.deletingLastPathComponent()) }
            let doc = try await document([("v1", "a", "s", from, from + 0.9, 0)], assets: ["s": src], titles: [("v2", Self.sign)])
            let r = try await Exporter().export(doc, to: out)
            #expect(r.path == .transcode && r.note?.contains("文字片段") == true)
            let size = switch sample {
            case .edit: CGSize(width: 640, height: 360)
            case .rotated: CGSize(width: 360, height: 640)
            case .hlg, .tone: CGSize(width: 320, height: 180)
            }
            let whole = CGRect(origin: .zero, size: size)
            let during = try await grayFrame(out, at: 0.22, size: size), sourceDuring = try await grayFrame(src, at: from + 0.22, size: size)
            #expect(meanDiff(during, sourceDuring, in: Self.textBox(size), width: size.width) > 25)
            #expect(meanDiff(during, sourceDuring, in: Self.corner, width: size.width) < 3)
            let after = try await grayFrame(out, at: 0.62, size: size), sourceAfter = try await grayFrame(src, at: from + 0.62, size: size)
            #expect(meanDiff(after, sourceAfter, in: whole, width: size.width) < 3)
        }

        /// 标题伸进视频后面的空档、一直到时间线末尾：合成器在空档里也出帧，标题照画，开始前还是黑的。
        @Test func titleOverGapIsDrawnFromItsStart() async throws {
            let edit = try await Sample.edit.url()
            let out = try Env.scratch("title-gap").appendingPathComponent("title.mov")
            defer { try? FileManager.default.removeItem(at: out.deletingLastPathComponent()) }
            let card = Clip(id: "t", asset: "", sourceIn: 0, sourceOut: ticks(0.4), start: ticks(0.7),
                            title: Title(text: "标题", size: 150), transform: Transform(x: 500, y: 500))
            let doc = try await document([("v1", "a", "e", 0.5, 1.0, 0)], assets: ["e": edit], titles: [("v2", card)])
            let r = try await Exporter().export(doc, to: out)
            #expect(r.duration == ticks(1.1))
            let size = CGSize(width: 640, height: 360), black = [UInt8](repeating: 0, count: 640 * 360)
            let before = try await grayFrame(out, at: 0.6, size: size), during = try await grayFrame(out, at: 0.9, size: size)
            #expect(meanDiff(before, black, in: Self.textBox(size), width: 640) < 3)
            #expect(meanDiff(during, black, in: Self.textBox(size), width: 640) > 60)
        }

        @Test func passthroughWithTitleIsRefused() async throws {
            let edit = try await Sample.edit.url()
            let out = try Env.scratch("title-refuse").appendingPathComponent("title.mov")
            defer { try? FileManager.default.removeItem(at: out.deletingLastPathComponent()) }
            let doc = try await document([("v1", "a", "e", 0.5, 1.5, 0)], assets: ["e": edit], titles: [("v2", Self.sign)])
            await #expect(throws: MediaError.self) { try await Exporter().export(doc, to: out, options: .init(mode: .passthrough)) }
            #expect(!FileManager.default.fileExists(atPath: out.path))
        }

        @Test func grabbedFrameHasTitle() async throws {
            let edit = try await Sample.edit.url()
            let plain = try await document([("v1", "a", "e", 0.5, 1.5, 0)], assets: ["e": edit])
            let titled = try await document([("v1", "a", "e", 0.5, 1.5, 0)], assets: ["e": edit], titles: [("v2", Self.sign)])
            let grabber = FrameGrabber()
            let size = CGSize(width: 640, height: 360)
            func grab(_ doc: Document, _ s: Double) async throws -> [UInt8] {
                try gray(try await grabber.frame(doc, at: ticks(s), maxDimension: 640, format: .png).data, size: size)
            }
            let a = try await grab(plain, 0.22), b = try await grab(titled, 0.22)
            #expect(meanDiff(a, b, in: Self.textBox(size), width: 640) > 25)
            #expect(meanDiff(a, b, in: Self.corner, width: 640) < 3)
            let c = try await grab(plain, 0.62), d = try await grab(titled, 0.62)
            #expect(meanDiff(c, d, in: CGRect(origin: .zero, size: size), width: 640) < 3)
        }

        /// 预览：标题在画面里（不再有叠加层），和取画面出的是同一个合成器的画面；标题时段外没有字。
        /// 两边的图片色彩空间不一样（预览转成 sRGB，取画面带合成器出画的色彩空间），都按色彩管理画进 sRGB 再比。
        @MainActor @Test func previewShowsTheSameFrameAsTheGrabber() async throws {
            let edit = try await Sample.edit.url()
            let doc = try await document([("v1", "a", "e", 0.5, 2.5, 0)], assets: ["e": edit], titles: [("v2", Self.sign)])
            let size = CGSize(width: 640, height: 360)
            let preview = PreviewController()
            let grabber = FrameGrabber()
            let source = AVAssetImageGenerator(asset: AVURLAsset(url: edit))
            source.requestedTimeToleranceBefore = .zero
            source.requestedTimeToleranceAfter = .zero
            for (at, titled) in [(0.2, true), (0.6, false)] {
                try await preview.load(try await CompositionBuilder().build(doc), at: ticks(at))
                let shown = try srgbGray(try #require(preview.currentFrame()), size: size)
                let png = try await grabber.frame(doc, at: ticks(at), maxDimension: 640, format: .png).data
                let grabbed = try srgbGray(try #require(CGImageSourceCreateWithData(png as CFData, nil).flatMap {
                    CGImageSourceCreateImageAtIndex($0, 0, nil) }), size: size)
                let d = meanDiff(shown, grabbed, in: CGRect(origin: .zero, size: size), width: 640)
                #expect(d < 2, "\(at) 秒：\(d)")
                let plain = try srgbGray(try await source.image(at: CMTime(seconds: 0.5 + at, preferredTimescale: 90_000)).image, size: size)
                let text = meanDiff(shown, plain, in: Self.textBox(size), width: 640)
                #expect((text > 25) == titled, "\(at) 秒：字的那块和源片差 \(text)")
            }
        }
    }
}

/// 视频 `seconds` 处那一帧（转正后）缩到 `size` 的灰度。
func grayFrame(_ url: URL, at seconds: Double, size: CGSize) async throws -> [UInt8] {
    let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
    generator.appliesPreferredTrackTransform = true
    generator.requestedTimeToleranceBefore = .zero
    generator.requestedTimeToleranceAfter = .zero
    return try gray(try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 90_000)).image, size: size)
}

func gray(_ data: Data, size: CGSize) throws -> [UInt8] {
    let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
    return try gray(try #require(CGImageSourceCreateImageAtIndex(source, 0, nil)), size: size)
}

func gray(_ image: CGImage, size: CGSize) throws -> [UInt8] {
    let w = Int(size.width), h = Int(size.height)
    var pixels = [UInt8](repeating: 0, count: w * h)
    let ok = pixels.withUnsafeMutableBytes { buf -> Bool in
        guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return true
    }
    try #require(ok)
    return pixels
}

/// 按色彩管理画进 sRGB，再按 BT.601 的系数取亮度（来自不同色彩空间的图片也比得了）。
func srgbGray(_ image: CGImage, size: CGSize) throws -> [UInt8] {
    let w = Int(size.width), h = Int(size.height)
    var rgba = [UInt8](repeating: 0, count: w * h * 4)
    let ok = rgba.withUnsafeMutableBytes { buf -> Bool in
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return true
    }
    try #require(ok)
    return (0..<w * h).map { i in UInt8((77 * Int(rgba[4 * i]) + 150 * Int(rgba[4 * i + 1]) + 29 * Int(rgba[4 * i + 2]) + 128) >> 8) }
}

/// 两张同样大小灰度图在 `rect`（左上角原点）里的平均绝对差。
func meanDiff(_ a: [UInt8], _ b: [UInt8], in rect: CGRect, width: CGFloat) -> Double {
    let w = Int(width)
    var sum = 0, n = 0
    for y in Int(rect.minY)..<Int(rect.maxY) {
        for x in Int(rect.minX)..<Int(rect.maxX) {
            sum += abs(Int(a[y * w + x]) - Int(b[y * w + x]))
            n += 1
        }
    }
    return n == 0 ? 0 : Double(sum) / Double(n)
}
