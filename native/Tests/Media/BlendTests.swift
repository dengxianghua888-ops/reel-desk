// 转场：六种都画出来，窗口中点那一帧取画面、预览、导出是同一帧；窗口外的帧和没加转场时逐像素一样；素材不够时窗口里
// 停在前片尾帧、本片首帧；前片和本片放在两条合成视频轨上。
import AVFoundation
import CoreGraphics
import Foundation
import Kernel
@testable import Media
import Testing

extension MediaTests {
    @Suite(.serialized) struct BlendTests {
        static let size = CGSize(width: 640, height: 360)
        static let whole = CGRect(origin: .zero, size: size)

        /// 640×360、30 帧、4 秒的纯灰视频（`hex` 是 RGB）。
        static func solid(_ hex: String, in dir: URL) async throws -> URL {
            let out = dir.appendingPathComponent("\(hex).mov")
            try await run(Env.ffmpeg, ["-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi",
                                       "-i", "color=c=0x\(hex):size=640x360:rate=30:duration=4",
                                       "-c:v", "libx264", "-preset", "ultrafast", "-bf", "0", "-g", "15", "-pix_fmt", "yuv420p", out.path])
            return out
        }

        static func grab(_ doc: Document, _ seconds: Double, _ grabber: FrameGrabber = FrameGrabber()) async throws -> CGImage {
            let png = try await grabber.frame(doc, at: ticks(seconds), maxDimension: 640, format: .png).data
            return try #require(CGImageSourceCreateWithData(png as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        }

        static func mean(_ g: [UInt8], _ r: CGRect) -> Double {
            meanDiff(g, [UInt8](repeating: 0, count: g.count), in: r, width: size.width)
        }

        /// 亮、暗两种灰交替的 7 个片段，每个 1 秒（素材 1–2 秒，前后都有余量），第 k 个开头挂第 k 种转场、0.4 秒，窗口
        /// 以第 k 秒为中心。中点那一帧：叠化和「前片不透明度一半叠在本片上」一样（都在线性光里混）；闪黑全黑；擦除一半
        /// 前片、一半本片，硬边在正中，方向按种类。取画面、预览、导出出的是同一帧。再看四分之一处（切点前、前片上）：
        /// 叠化更像前片，闪黑是变暗了的前片，擦除只扫过了四分之一（看出进度的方向）。
        @MainActor @Test func everyTransitionAtItsMidpoint() async throws {
            let dir = try Env.scratch("blend")
            defer { try? FileManager.default.removeItem(at: dir) }
            let assets = ["l": try await Self.solid("E0E0E0", in: dir), "d": try await Self.solid("404040", in: dir)]
            let kinds = Transition.Kind.allCases
            let clips = (0...kinds.count).map { k in
                ("v1", Clip(id: "c\(k)", asset: k % 2 == 0 ? "l" : "d", sourceIn: second, sourceOut: 2 * second, start: Ticks(k) * second,
                            transition: k == 0 ? nil : Transition(kind: kinds[k - 1], duration: ticks(0.4))))
            }
            let doc = try await document([], assets: assets, titles: clips)
            let timeline = try await CompositionBuilder().build(doc)
            // 前后两片在两条合成视频轨上（加底轨三条），相邻窗口互不重叠，两条够用。
            #expect(try await timeline.composition.loadTracks(withMediaType: .video).count == 3)
            let out = dir.appendingPathComponent("out.mov")
            _ = try await Exporter().export(doc, to: out, options: ExportOptions(mode: .transcode))
            let exported = AVAssetImageGenerator(asset: AVURLAsset(url: out))
            exported.requestedTimeToleranceBefore = .zero
            exported.requestedTimeToleranceAfter = .zero
            let preview = PreviewController()
            let grabber = FrameGrabber()
            let light = Self.mean(try srgbGray(try await Self.grab(doc, 0.5, grabber), size: Self.size), Self.whole)
            let dark = Self.mean(try srgbGray(try await Self.grab(doc, 1.5, grabber), size: Self.size), Self.whole)
            #expect(light > 200 && dark < 80)
            let (left, right) = (CGRect(x: 0, y: 0, width: 316, height: 360), CGRect(x: 324, y: 0, width: 316, height: 360))
            let (top, bottom) = (CGRect(x: 0, y: 0, width: 640, height: 176), CGRect(x: 0, y: 184, width: 640, height: 176))
            for (i, kind) in kinds.enumerated() {
                let k = i + 1, at = Double(k)
                let (from, to) = k % 2 == 0 ? ("d", "l") : ("l", "d")
                let shown = try srgbGray(try await Self.grab(doc, at, grabber), size: Self.size)
                func level(_ asset: String) -> Double { asset == "l" ? light : dark }
                func expect(_ region: CGRect, _ asset: String, in frame: [UInt8]? = nil) {
                    let m = Self.mean(frame ?? shown, region)
                    #expect(abs(m - level(asset)) < 3, "\(kind)：\(region) 是 \(m)，应是 \(asset) 的 \(level(asset))")
                }
                switch kind {
                case .dissolve:
                    let half = try await document([], assets: assets, titles: [
                        ("v1", Clip(id: "u", asset: to, sourceIn: second, sourceOut: 2 * second, start: 0)),
                        ("v2", Clip(id: "o", asset: from, sourceIn: second, sourceOut: 2 * second, start: 0, transform: Transform(opacity: 500))),
                    ])
                    let reference = try srgbGray(try await Self.grab(half, 0.5), size: Self.size)
                    let d = meanDiff(shown, reference, in: Self.whole, width: 640)
                    #expect(d < 2, "叠化中点和半透明叠放差 \(d)")
                    #expect(Self.mean(shown, Self.whole) > dark + 20 && Self.mean(shown, Self.whole) < light - 20)
                case .dipToBlack: #expect(Self.mean(shown, Self.whole) < 3)
                case .wipeLeft: expect(left, from); expect(right, to)
                case .wipeRight: expect(left, to); expect(right, from)
                case .wipeUp: expect(top, from); expect(bottom, to)
                case .wipeDown: expect(top, to); expect(bottom, from)
                }
                let quarter = try srgbGray(try await Self.grab(doc, at - 0.1, grabber), size: Self.size), m = Self.mean(quarter, Self.whole)
                switch kind {
                case .dissolve: #expect(abs(m - level(from)) < abs(m - level(to)), "叠化四分之一处 \(m)")
                case .dipToBlack: #expect(m > 3 && m < level(from) - 5, "闪黑四分之一处 \(m)")
                case .wipeLeft: expect(CGRect(x: 0, y: 0, width: 470, height: 360), from, in: quarter)
                    expect(CGRect(x: 490, y: 0, width: 150, height: 360), to, in: quarter)
                case .wipeRight: expect(CGRect(x: 0, y: 0, width: 150, height: 360), to, in: quarter)
                    expect(CGRect(x: 170, y: 0, width: 470, height: 360), from, in: quarter)
                case .wipeUp: expect(CGRect(x: 0, y: 0, width: 640, height: 260), from, in: quarter)
                    expect(CGRect(x: 0, y: 280, width: 640, height: 80), to, in: quarter)
                case .wipeDown: expect(CGRect(x: 0, y: 0, width: 640, height: 80), to, in: quarter)
                    expect(CGRect(x: 0, y: 100, width: 640, height: 260), from, in: quarter)
                }
                try await preview.load(timeline, at: ticks(at))
                let previewed = try srgbGray(try #require(preview.currentFrame()), size: Self.size)
                let p = meanDiff(previewed, shown, in: Self.whole, width: 640)
                #expect(p < 2, "\(kind)：预览和取画面差 \(p)")
                let encoded = try srgbGray(try await exported.image(at: CMTime(seconds: at, preferredTimescale: 90_000)).image, size: Self.size)
                let e = meanDiff(encoded, shown, in: Self.whole, width: 640)
                #expect(e < 3, "\(kind)：导出和取画面差 \(e)")
            }
        }

        /// 窗口外的帧和同一份文档去掉转场时逐像素一样（窗口两头各取紧挨着的一刻）；窗口里的不一样（样片前后两段图案
        /// 差不多，只有会动的那几块不同，不比差多少）。
        @Test func outsideTheWindowIsUntouched() async throws {
            let edit = try await Sample.edit.url()
            func doc(_ on: Bool) async throws -> Document {
                try await document([], assets: ["e": edit], titles: [
                    ("v1", Clip(id: "a", asset: "e", sourceIn: ticks(0.5), sourceOut: ticks(1.5), start: 0)),
                    ("v1", Clip(id: "b", asset: "e", sourceIn: ticks(3), sourceOut: ticks(4), start: second,
                                transition: on ? Transition(kind: .dissolve, duration: ticks(0.4)) : nil)),   // [0.8, 1.2)
                    ("v1", Clip(id: "c", asset: "e", sourceIn: ticks(1), sourceOut: ticks(2), start: 2 * second,
                                transition: on ? Transition(kind: .wipeLeft, duration: ticks(0.2)) : nil)),   // [1.9, 2.1)
                ])
            }
            let plain = try await doc(false), blended = try await doc(true)
            let grabber = FrameGrabber()
            for at in [0.1, 0.79, 1.2, 1.5, 1.89, 2.1, 2.9] {
                let a = try rgba(try await Self.grab(plain, at, grabber)), b = try rgba(try await Self.grab(blended, at, grabber))
                #expect(a == b, "\(at) 秒：\(zip(a, b).filter { $0 != $1 }.count) 个字节不一样")
            }
            for at in [1.0, 2.0] {
                let a = try rgba(try await Self.grab(plain, at, grabber)), b = try rgba(try await Self.grab(blended, at, grabber))
                #expect(a != b, "\(at) 秒在窗口里")
            }
        }

        /// 前片出点在样片第 177 帧起点（177.25/30 秒，后面的素材不够窗口后一半的 0.2 秒），本片从素材 0.1 秒起（入点前的
        /// 余量不够前一半）：内核标了两边都停帧。窗口前一半（切点前）本片停在入点那帧（不是先放 0.1 秒余量再停）；后一半
        /// （切点后）前片停在出点前那帧（第 176 帧，不是出点后的第 177 帧）。往左擦：0.9、0.95 秒右边那条已经擦成本片，
        /// 1.05、1.1 秒左边那条还是前片；两刻一样（停住了），和该停的那帧一样，不是黑的（没放上画面时是黑）。
        @Test func windowHoldsTheEndFrames() async throws {
            let edit = try await Sample.edit.url()
            let out = ticks(177.25 / 30)
            let doc = try await document([], assets: ["e": edit], titles: [
                ("v1", Clip(id: "a", asset: "e", sourceIn: out - second, sourceOut: out, start: 0)),
                ("v1", Clip(id: "b", asset: "e", sourceIn: ticks(0.1), sourceOut: ticks(1.1), start: second,
                            transition: Transition(kind: .wipeLeft, duration: ticks(0.4)))),
            ])
            let window = try #require(doc.transitionWindow(clip: "b"))
            #expect(window.range == ticks(0.8)..<ticks(1.2) && window.previousHolds && window.clipHolds)
            let last = try await grayFrame(edit, at: 176.0 / 30, size: Self.size)
            let opening = try await grayFrame(edit, at: 0.1, size: Self.size)
            let (left, right) = (CGRect(x: 0, y: 0, width: 150, height: 360), CGRect(x: 490, y: 0, width: 150, height: 360))
            for (other, still, region) in [(0.0, opening, right), (177.25 / 30, last, left)] {
                let d0 = meanDiff(try await grayFrame(edit, at: other, size: Self.size), still, in: region, width: 640)
                #expect(d0 > 2, "\(other) 秒那帧和该停的那帧在这块只差 \(d0)，分不出停的是哪帧")
            }
            let grabber = FrameGrabber()
            for (times, region, still, name) in [([0.9, 0.95], right, opening, "入点那帧"),
                                                 ([1.05, 1.1], left, last, "出点前那帧")] {
                var shown: [[UInt8]] = []
                for at in times { shown.append(try gray(try await Self.grab(doc, at, grabber), size: Self.size)) }
                for (at, g) in zip(times, shown) {
                    let d = meanDiff(g, still, in: region, width: 640)
                    #expect(d < 3 && Self.mean(g, region) > 30, "\(at) 秒：和\(name)差 \(d)，平均亮度 \(Self.mean(g, region))")
                }
                #expect(meanDiff(shown[0], shown[1], in: region, width: 640) < 1, "\(name)没停住")
            }
        }
    }
}

/// 图片按色彩管理画进 sRGB 的 RGBA 字节（640×360）。
func rgba(_ image: CGImage) throws -> [UInt8] {
    var out = [UInt8](repeating: 0, count: 640 * 360 * 4)
    let ok = out.withUnsafeMutableBytes { buf -> Bool in
        guard let ctx = CGContext(data: buf.baseAddress, width: 640, height: 360, bitsPerComponent: 8, bytesPerRow: 640 * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return false }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: 640, height: 360))
        return true
    }
    try #require(ok)
    return out
}
