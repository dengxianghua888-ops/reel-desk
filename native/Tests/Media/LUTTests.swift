// LUT：.cube 登记时整份解析，坏的、不支持的登记被拒；套在片段画面最前面（不透明度之前），按 .cube 的顺序（红变化
// 最快）查表，强度按比例和原样的混，强度 0 和没套一模一样。
import AVFoundation
import CoreVideo
import Foundation
import Kernel
@testable import Media
import Testing

extension MediaTests {
    @Suite(.serialized) struct LUTTests {
        /// 一份 .cube：边长 `n`，每格按 `f` 算（输入、输出都是 0…1），红变化最快。
        static func cube(_ n: Int, header: String = "", _ f: (Double, Double, Double) -> (Double, Double, Double)) -> String {
            var s = header + "LUT_3D_SIZE \(n)\n"
            for b in 0..<n { for g in 0..<n { for r in 0..<n {
                let x = Double(n - 1), o = f(Double(r) / x, Double(g) / x, Double(b) / x)
                s += "\(o.0) \(o.1) \(o.2)\n"
            } } }
            return s
        }
        static let invert = cube(2) { (1 - $0, 1 - $1, 1 - $2) }
        static let swap = cube(2) { r, g, b in (b, g, r) }   // 红蓝对调

        static func write(_ text: String, _ name: String, in dir: URL) throws -> URL {
            let url = dir.appendingPathComponent(name)
            try Data(text.utf8).write(to: url)
            return url
        }

        /// 坏的、不支持的 .cube 在登记时就被拒（工程里没有这个素材）；好的登记上，记下格子边长。
        @Test func badCubeFilesAreRefusedAtImport() async throws {
            let dir = try Env.scratch("lut-import")
            defer { try? FileManager.default.removeItem(at: dir) }
            let good = "# 注释\r\nTITLE \"测试\"\r\n\r\nDOMAIN_MIN 0 0 0\r\nDOMAIN_MAX 1 1 1\r\n"
            // 坏了的（invalid）和不支持的（unsupported）分开报，说法不一样。
            let bad: [String: (String, unsupported: Bool)] = [
                "空的": ("", false),
                "没有边长": ("0 0 0\n1 1 1\n", false),
                "少一行": (String(Self.invert.split(separator: "\n").dropLast().joined(separator: "\n")), false),
                "多一行": (Self.invert + "0 0 0\n", false),
                "一行两个数": (Self.invert.replacingOccurrences(of: "\n1.0 1.0 1.0\n", with: "\n1.0 1.0\n"), false),
                "一行四个数": (Self.invert.replacingOccurrences(of: "\n1.0 1.0 1.0\n", with: "\n1.0 1.0 1.0 1.0\n"), false),
                "不是数": (Self.invert.replacingOccurrences(of: "\n1.0 1.0 1.0\n", with: "\n1.0 1.0 x\n"), false),
                "关键字在数据后": (Self.invert + "TITLE \"x\"\n", false),
                "1D": ("LUT_1D_SIZE 2\n0 0 0\n1 1 1\n", true),
                "定义域": ("DOMAIN_MAX 2 2 2\n" + Self.invert, true),
                "边长 1": ("LUT_3D_SIZE 1\n0 0 0\n", true),
                "边长 129": ("LUT_3D_SIZE 129\n", true),
                "边长 1e30": ("LUT_3D_SIZE 1e30\n", true),
                "边长 2.5": ("LUT_3D_SIZE 2.5\n" + Self.invert.split(separator: "\n").dropFirst().joined(separator: "\n"), false),
            ]
            let engine = try Engine.open(dir.appendingPathComponent("project.db").path)
            for (name, (text, unsupported)) in bad.sorted(by: { $0.key < $1.key }) {
                let url = try Self.write(text, "\(name).cube", in: dir)
                do {
                    _ = try await engine.perform(try await MediaProbe.importAsset(id: name, path: url.path), actor: "media-tests")
                    Issue.record("\(name)：登记上了")
                } catch let error as MediaError {
                    if case .unsupported = error { #expect(unsupported, "\(name)：\(error)") } else {
                        #expect(!unsupported, "\(name)：\(error)")
                        if case .invalid = error {} else { Issue.record("\(name)：\(error)") }
                    }
                }
            }
            await #expect(throws: MediaError.self) { try await MediaProbe.info(dir.appendingPathComponent("不存在.cube")) }
            #expect(await engine.document().assets.isEmpty)
            let url = try Self.write(Self.cube(3, header: good) { ($0, $1, $2) }, "好.CUBE", in: dir)
            _ = try await engine.perform(try await MediaProbe.importAsset(id: "l", path: url.path), actor: "media-tests")
            let media = try #require(await engine.document().assets["l"]).media
            #expect(media.lut == 3 && media.codec == "cube" && !media.hasAudio && media.width == 0)
            await engine.close()
        }

        /// 合成器画一帧：一层素材（源帧 `src`，缩放 `scale`、不透明度 `opacity`），套 `lut`、强度 `amount`。返回亮度平面
        /// 正中那个点（8 位视频范围）。
        static func render(_ src: CVPixelBuffer, lut: CubeLUT?, amount: Int = 1000, scale: Int = 1000, opacity: Int = 1000) throws -> Int {
            let clip = Clip(id: "a", asset: "e", sourceIn: 0, sourceOut: second, start: 0, transform: Transform(scale: scale, opacity: opacity),
                            grade: lut == nil ? nil : Grade(lut: "l", amount: amount))
            let ins = CanvasInstruction(timeRange: CMTimeRange(start: .zero, duration: CMTime(value: 1, timescale: 1)),
                                        layers: [CanvasLayer(clip: clip, content: .video(track: 1, transform: .identity), lut: lut)],
                                        color: MaskBlurTests.color)
            let out = try MaskBlurTests.buffer(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
            let frame = try CanvasRender.frame(ins, at: .zero, size: CGSize(width: 640, height: 360),
                                               format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, source: { _ in src }, newBuffer: { out })
            CVPixelBufferLockBaseAddress(frame, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
            let base = try #require(CVPixelBufferGetBaseAddressOfPlane(frame, 0)).assumingMemoryBound(to: UInt8.self)
            return Int(base[180 * CVPixelBufferGetBytesPerRowOfPlane(frame, 0) + 320])
        }

        /// 640×360 的纯色 BGRA 源帧。
        static func color(_ r: UInt8, _ g: UInt8, _ b: UInt8) throws -> CVPixelBuffer {
            let buf = try MaskBlurTests.buffer(kCVPixelFormatType_32BGRA)
            CVPixelBufferLockBaseAddress(buf, [])
            let base = try #require(CVPixelBufferGetBaseAddress(buf)).assumingMemoryBound(to: UInt8.self)
            for y in 0..<360 {
                for x in 0..<640 { (base + y * CVPixelBufferGetBytesPerRow(buf) + 4 * x).update(from: [b, g, r, 255], count: 4) }
            }
            CVPixelBufferUnlockBaseAddress(buf, [])
            CVBufferSetAttachments(buf, CanvasRender.attachments(MaskBlurTests.color) as CFDictionary, .shouldPropagate)
            return buf
        }

        /// 查表顺序：红蓝对调的表把红变成蓝（顺序弄反了会是原样）。强度 500 的反相表把白混成一半：和白在不透明度 500
        /// 时一样（都在线性光里混）。LUT 在不透明度之前：反相后的黑再减半还是黑。强度 0 和没套一样。
        @Test func lutIsLookedUpInOrderAndMixedByAmount() throws {
            let swap = try CubeLUT.parse(Data(Self.swap.utf8), name: "swap"), invert = try CubeLUT.parse(Data(Self.invert.utf8), name: "invert")
            let red = try Self.color(255, 0, 0), blue = try Self.color(0, 0, 255), white = try Self.color(255, 255, 255)
            let (yRed, yBlue) = (try Self.render(red, lut: nil), try Self.render(blue, lut: nil))
            #expect(yRed - yBlue > 20)
            #expect(abs(try Self.render(red, lut: swap) - yBlue) <= 1)
            #expect(abs(try Self.render(white, lut: invert) - 16) <= 1)
            #expect(abs(try Self.render(white, lut: invert, amount: 500) - (try Self.render(white, lut: nil, opacity: 500))) <= 1)
            #expect(abs(try Self.render(white, lut: invert, opacity: 500) - 16) <= 1)
            for scale in [1000, 800] {
                #expect(try Self.render(red, lut: swap, amount: 0, scale: scale) == (try Self.render(red, lut: nil, scale: scale)))
            }
        }

        /// 真实路径（登记 .cube、片段套上、组装、取画面）：强度 0 和没套逐像素一样（单轨直读和按画布摆的各一）；强度
        /// 1000 的反相表把亮的变暗、暗的变亮。
        @Test func gradedClipThroughTheRealPath() async throws {
            let dir = try Env.scratch("lut-path")
            defer { try? FileManager.default.removeItem(at: dir) }
            let assets = ["e": try await Sample.edit.url(), "l": try Self.write(Self.invert, "invert.cube", in: dir)]
            func doc(_ grade: Grade?, scale: Int) async throws -> Document {
                try await document([], assets: assets, titles: [("v1", Clip(id: "a", asset: "e", sourceIn: second, sourceOut: 2 * second,
                                                                           start: 0, transform: Transform(scale: scale), grade: grade))])
            }
            let grabber = FrameGrabber()
            for scale in [1000, 800] {
                let plain = try rgba(try await BlendTests.grab(try await doc(nil, scale: scale), 0.5, grabber))
                let zero = try rgba(try await BlendTests.grab(try await doc(Grade(lut: "l", amount: 0), scale: scale), 0.5, grabber))
                #expect(plain == zero, "缩放 \(scale)：\(zip(plain, zero).filter { $0 != $1 }.count) 个字节不一样")
            }
            let size = CGSize(width: 640, height: 360), box = CGRect(x: 200, y: 100, width: 240, height: 160)
            let plain = try srgbGray(try await BlendTests.grab(try await doc(nil, scale: 1000), 0.5, grabber), size: size)
            let full = try srgbGray(try await BlendTests.grab(try await doc(Grade(lut: "l"), scale: 1000), 0.5, grabber), size: size)
            // 反相：亮的地方变暗、暗的变亮（具体值在上一条用合成器直接量过；这里两边色彩空间换算不同，不比码值）。
            let pairs = zip(plain, full).enumerated().filter { box.contains(CGPoint(x: $0.offset % 640, y: $0.offset / 640)) }.map(\.element)
            let bright = pairs.filter { $0.0 > 180 }, dim = pairs.filter { $0.0 < 70 }
            #expect(!bright.isEmpty && !dim.isEmpty)
            #expect(bright.allSatisfy { $0.1 < 120 } && dim.allSatisfy { $0.1 > 140 })
        }
    }
}
