// 蒙版和模糊：直接叫合成器（CanvasRender.frame）画合成的白场、棋盘格，量形状、旋转、反转、羽化过渡带、模糊和区域；
// 标题带蒙版、带蒙版的片段走真实路径（组装 + 取画面）。合成在线性光里做，码值不是线性的：亮度和同一个合成器画的
// 「不透明度 p 的白」比。
import AVFoundation
import CoreVideo
import Foundation
import Kernel
@testable import Media
import Testing

extension MediaTests {
    @Suite(.serialized) struct MaskBlurTests {
        typealias Area = (x: Range<Int>, y: Range<Int>)
        static let w = 640, h = 360
        static let color = ColorTags(primaries: AVVideoColorPrimaries_ITU_R_709_2, transfer: AVVideoTransferFunction_ITU_R_709_2,
                                     matrix: AVVideoYCbCrMatrix_ITU_R_709_2)

        /// 矩形留下里面；横条转 45 度是顺时针；反转的椭圆留下外面，外接框的角上算外面（矩形的话是里面）。
        @Test func masksKeepTheirShape() throws {
            let src = try Self.source { _, _ in 255 }
            // 矩形：中心 (160, 180)，192×144 → x 64…256、y 108…252。
            let rect = try Self.render(Self.clip(mask: Mask(shape: .rect, x: 250, y: 500, w: 300, h: 400)), src)
            #expect(Self.all(rect, (66..<254, 110..<250), white: true))
            for a: Area in [(0..<62, 0..<360), (258..<640, 0..<360), (64..<256, 0..<106), (64..<256, 254..<360)] {
                #expect(Self.all(rect, a, white: false), "矩形外 \(a)")
            }
            // 384×36 的横条顺时针转 45 度：右下方向上的点在条里，右上方向上的不在。
            let bar = try Self.render(Self.clip(mask: Mask(shape: .rect, x: 500, y: 500, w: 600, h: 100, rotation: 450)), src)
            #expect(Self.all(bar, [(420, 280), (220, 80)], white: true) && Self.all(bar, [(420, 80), (220, 280)], white: false))
            // 反转的椭圆：中心 (320, 180)，半轴 160、90；量 12 个方向上 0.9 倍和 1.1 倍处。
            let hole = try Self.render(Self.clip(mask: Mask(shape: .ellipse, x: 500, y: 500, w: 500, h: 500, inverted: true)), src)
            func ring(_ r: Double) -> [(Int, Int)] {
                (0..<12).map { k in (Int(320 + r * 160 * cos(Double(k) * .pi / 6)), Int(180 + r * 90 * sin(Double(k) * .pi / 6))) }
            }
            #expect(Self.all(hole, ring(0.9) + [(320, 180)], white: false))
            #expect(Self.all(hole, ring(1.1) + [(448, 252), (192, 108)], white: true))
        }

        /// 羽化宽度 = 10%–90% 过渡带（定义在 Effects.swift 的 feather）：羽化 100 是短边的 1/10，36 像素；形状的边落在
        /// 50%。反转后一样宽。模糊在蒙版前面：带模糊的硬边蒙版，边还是硬的。
        @Test func featherIsTheTenToNinetyBand() throws {
            let src = try Self.source { _, _ in 255 }
            let levels = try [0.1, 0.5, 0.9].map { try Self.level($0) }
            for (feather, inverted, blur) in [(100, false, nil), (100, true, nil), (0, false, Blur(amount: 50))] as [(Int, Bool, Blur?)] {
                // 竖着的两条边在 x = 160、480，高度出画；量左边那条（第 60…259 列），反转时倒着量、换回从左数。
                let mask = Mask(shape: .rect, x: 500, y: 500, w: 500, h: 3000, feather: feather, inverted: inverted)
                let row = try Self.render(Self.clip(mask: mask, blur: blur), src)[180 * Self.w + 60..<180 * Self.w + 260]
                    .map { Double($0) }
                let x = levels.map { Self.crossing(inverted ? Array(row.reversed()) : row, $0) }.map { inverted ? 259 - $0 : 60 + $0 }
                let band = abs(x[2] - x[0]), want = Double(feather) * 0.36
                print("蒙版：羽化 \(feather)（\(want) 像素）\(inverted ? "反转" : "")\(blur == nil ? "" : "加模糊")，"
                      + "10%–90% 带宽 \(band)，50% 在 \(x[1])")
                #expect(abs(band - want) <= 1.5, "过渡带 \(band) 像素，应是 \(want)")
                #expect(abs(x[1] - 159.5) <= 1, "50% 落在 \(x[1])，边在第 160 列的左边")
            }
        }

        /// 整个模糊：细节没了，亮度（线性光的平均）不变，四边不发黑（先把边往外延再模糊）。棋盘格 8 像素一格，强度 50 是
        /// 半径 18 像素。四个角不量：延出去的是角上那一格的颜色，本来就偏。区域模糊：区域外和不模糊时一样，反转的反过来。
        @Test func blurSoftensWithoutDarkEdgesAndKeepsToTheRegion() throws {
            let checker = try Self.source { x, y in (x / 8 + y / 8) % 2 == 0 ? 255 : 0 }
            let sharp = try Self.render(Self.clip(), checker), soft = try Self.render(Self.clip(blur: Blur(amount: 50)), checker)
            let middle: Area = (40..<600, 40..<320), half = try Self.level(0.5)
            let edges: [Area] = [(40..<600, 0..<3), (40..<600, 357..<360), (0..<3, 40..<320), (637..<640, 40..<320)]
            print("模糊：起伏 \(Self.spread(sharp, middle)) → \(Self.spread(soft, middle))，平均 \(Self.mean(soft, middle))"
                  + "（一半白 \(half)），四边 \(edges.map { Int(Self.mean(soft, $0).rounded()) })")
            #expect(Self.spread(sharp, middle) > 80 && Self.spread(soft, middle) < 2)
            #expect(abs(Self.mean(soft, middle) - half) < 3)
            for e in edges { #expect(abs(Self.mean(soft, e) - half) < 4, "边上 \(e) 平均 \(Self.mean(soft, e))，一半白是 \(half)") }
            for inverted in [false, true] {
                let region = Mask(shape: .rect, x: 250, y: 500, w: 500, h: 1000, inverted: inverted)   // 左半边，x 0…320
                let got = try Self.render(Self.clip(blur: Blur(amount: 50, region: region)), checker)
                let kept = inverted ? 0..<316 : 324..<640, blurred = inverted ? 360..<600 : 40..<280
                let worst = (0..<Self.h).flatMap { y in kept.map { abs(Int(got[y * Self.w + $0]) - Int(sharp[y * Self.w + $0])) } }.max()
                #expect(worst ?? 99 <= 1, "\(inverted ? "反转：" : "")区域外最大差 \(worst ?? 99)")
                #expect(Self.spread(got, (blurred, 40..<320)) < 2, "\(inverted ? "反转：" : "")区域里还有起伏")
            }
        }

        /// 蒙版跟着片段的摆放走：缩一半放在左上四分之一，留左半边；放正中顺时针转 90 度（占 x 230…410、y 20…340），
        /// 左半边转到上面。
        @Test func maskFollowsTheClip() throws {
            let src = try Self.source { _, _ in 255 }
            let left = Mask(shape: .rect, x: 250, y: 500, w: 500, h: 1000)
            let corner = try Self.render(Self.clip(Transform(x: 250, y: 250, scale: 500), mask: left), src)
            #expect(Self.all(corner, [(80, 90)], white: true) && Self.all(corner, [(240, 90), (480, 270)], white: false))
            let turned = try Self.render(Self.clip(Transform(scale: 500, rotation: 900), mask: left), src)
            #expect(Self.all(turned, [(320, 100)], white: true) && Self.all(turned, [(320, 260)], white: false))
        }

        /// 标题和素材走同一条：标题图留左半边，右半边和没有标题时一样，左半边和整条标题时一样。走真实路径（组装、取画面）。
        @Test func titleTakesAMaskToo() async throws {
            let edit = try await Sample.edit.url()
            let size = CGSize(width: 640, height: 360)
            func grab(_ titles: [(track: String, clip: Clip)]) async throws -> [UInt8] {
                let doc = try await document([("v1", "a", "e", 0, 1, 0)], assets: ["e": edit], titles: titles)
                return try gray(try await FrameGrabber().frame(doc, at: ticks(0.22), maxDimension: 640, format: .png).data, size: size)
            }
            var masked = TitleTests.sign
            masked.mask = Mask(shape: .rect, x: 250, y: 500, w: 500, h: 1000)
            let plain = try await grab([]), titled = try await grab([("v2", TitleTests.sign)]), half = try await grab([("v2", masked)])
            let box = TitleTests.textBox(size)
            let leftBox = CGRect(x: box.minX, y: box.minY, width: 317 - box.minX, height: box.height)
            let rightBox = CGRect(x: 323, y: box.minY, width: box.maxX - 323, height: box.height)
            #expect(meanDiff(titled, plain, in: rightBox, width: 640) > 25)   // 字两边都有
            #expect(meanDiff(half, plain, in: rightBox, width: 640) < 2, "右半边该没有字")
            #expect(meanDiff(half, titled, in: leftBox, width: 640) < 2, "左半边该和整条标题一样")
        }

        /// 只带蒙版或只带模糊的片段走合成器：组装出视频合成，不能纯剪切；蒙版外是黑的（没有原样交出源帧）。
        @Test func maskedOrBlurredClipIsComposed() async throws {
            let edit = try await Sample.edit.url()
            for masked in [true, false] {
                var clip = Clip(id: "a", asset: "e", sourceIn: ticks(0.5), sourceOut: ticks(1.5), start: 0)
                if masked { clip.mask = Mask(shape: .rect, x: 250, y: 500, w: 500, h: 1000) } else { clip.blur = Blur(amount: 20) }
                let doc = try await document([], assets: ["e": edit], titles: [("v1", clip)])
                #expect(try await CompositionBuilder().build(doc).videoComposition != nil)
                let out = try Env.scratch("maskblur").appendingPathComponent("cut.mov")
                defer { try? FileManager.default.removeItem(at: out.deletingLastPathComponent()) }
                await #expect(throws: MediaError.self) { try await Exporter().export(doc, to: out, options: .init(mode: .passthrough)) }
                guard masked else { continue }
                let frame = try gray(try await FrameGrabber().frame(doc, at: ticks(0.2), maxDimension: 640, format: .png).data,
                                     size: CGSize(width: 640, height: 360))
                #expect(frame.indices.allSatisfy { $0 % 640 < 324 || frame[$0] <= 3 }, "蒙版外（右半边）该是黑的")
            }
        }

        static func clip(_ transform: Transform = Transform(), mask: Mask? = nil, blur: Blur? = nil) -> Clip {
            Clip(id: "a", asset: "e", sourceIn: 0, sourceOut: ticks(1), start: 0, transform: transform, mask: mask, blur: blur)
        }

        /// 640×360 的 BGRA 源帧，`gray(x, y)`（左上原点）是灰度；标上和出画一样的色彩。
        static func source(_ gray: (Int, Int) -> UInt8) throws -> CVPixelBuffer {
            let b = try buffer(kCVPixelFormatType_32BGRA)
            CVPixelBufferLockBaseAddress(b, [])
            let base = try #require(CVPixelBufferGetBaseAddress(b)).assumingMemoryBound(to: UInt8.self)
            for y in 0..<h {
                for x in 0..<w {
                    let v = gray(x, y), p = base + y * CVPixelBufferGetBytesPerRow(b) + 4 * x
                    (p[0], p[1], p[2], p[3]) = (v, v, v, 255)
                }
            }
            CVPixelBufferUnlockBaseAddress(b, [])
            CVBufferSetAttachments(b, CanvasRender.attachments(color) as CFDictionary, .shouldPropagate)
            return b
        }

        static func buffer(_ format: OSType) throws -> CVPixelBuffer {
            var b: CVPixelBuffer?
            let attributes: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
                                             kCVPixelBufferMetalCompatibilityKey as String: true]
            CVPixelBufferCreate(nil, w, h, format, attributes as CFDictionary, &b)
            return try #require(b)
        }

        /// 合成器画一帧（一层素材，源帧 `src`），返回亮度平面（8 位视频范围，白 235、黑 16）。
        static func render(_ clip: Clip, _ src: CVPixelBuffer) throws -> [UInt8] {
            let ins = CanvasInstruction(timeRange: CMTimeRange(start: .zero, duration: CMTime(value: 1, timescale: 1)),
                                        layers: [CanvasLayer(clip: clip, content: .video(track: 1, transform: .identity))], color: color)
            let out = try buffer(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange), size = CGSize(width: w, height: h)
            let frame = try CanvasRender.frame(ins, at: .zero, size: size, format: CVPixelBufferGetPixelFormatType(out),
                                               source: { _ in src }, newBuffer: { out })
            CVPixelBufferLockBaseAddress(frame, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
            let base = try #require(CVPixelBufferGetBaseAddressOfPlane(frame, 0)).assumingMemoryBound(to: UInt8.self)
            return (0..<h).flatMap { y in (0..<w).map { base[y * CVPixelBufferGetBytesPerRowOfPlane(frame, 0) + $0] } }
        }

        /// 不透明度 `p` 的白放在黑底上的亮度：蒙版透明度、模糊后的平均都按这把尺子量。
        static func level(_ p: Double) throws -> Double {
            Double(try render(clip(Transform(opacity: Int(p * 1000))), try source { _, _ in 255 })[180 * w + 320])
        }

        /// 一块里全是白（≥ 233）或全是黑（≤ 18）。
        static func all(_ luma: [UInt8], _ a: Area, white: Bool) -> Bool {
            a.y.allSatisfy { y in a.x.allSatisfy { white ? luma[y * w + $0] >= 233 : luma[y * w + $0] <= 18 } }
        }
        static func all(_ luma: [UInt8], _ points: [(Int, Int)], white: Bool) -> Bool {
            points.allSatisfy { all(luma, ($0.0..<$0.0 + 1, $0.1..<$0.1 + 1), white: white) }
        }

        static func mean(_ luma: [UInt8], _ a: Area) -> Double {
            Double(a.y.reduce(0) { s, y in a.x.reduce(s) { $0 + Int(luma[y * w + $1]) } }) / Double(a.x.count * a.y.count)
        }

        /// 标准差。
        static func spread(_ luma: [UInt8], _ a: Area) -> Double {
            let m = mean(luma, a)
            let sum = a.y.reduce(0.0) { s, y in a.x.reduce(s) { $0 + (Double(luma[y * w + $1]) - m) * (Double(luma[y * w + $1]) - m) } }
            return (sum / Double(a.x.count * a.y.count)).squareRoot()
        }

        /// 往上走的一行里第一次越过 `level` 的位置（相邻两点线性插值），从 0 数。
        static func crossing(_ row: [Double], _ level: Double) -> Double {
            for i in 1..<row.count where row[i - 1] < level && row[i] >= level {
                return Double(i - 1) + (level - row[i - 1]) / (row[i] - row[i - 1])
            }
            return .nan
        }
    }
}
