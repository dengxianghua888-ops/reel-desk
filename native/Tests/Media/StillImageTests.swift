// 静图：登记只读头（摆正后的宽高、3 秒、拒绝哪些）；透明 PNG 盖在视频上、带方向的 JPEG 摆正，取帧、预览、导出一致；放再多帧
// 也只解一次；缓存按字节封顶；换过的文件不画；和视频之间的转场、撤销重做。图片都是现画的。
import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import Kernel
@testable import Media
import Testing
import UniformTypeIdentifiers

extension MediaTests {
    @Suite(.serialized) struct StillImageTests {
        /// 不用纯红纯蓝：360 高的画布按标清的原色出画，装不下 sRGB 的纯色。
        static let redRGB = [200.0, 60, 60], blueRGB = [60.0, 60, 200]
        static let red = CGColor(srgbRed: 200 / 255, green: 60 / 255, blue: 60 / 255, alpha: 1)
        static let blue = CGColor(srgbRed: 60 / 255, green: 60 / 255, blue: 200 / 255, alpha: 1)
        static let clear = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0)

        /// 左半 `left`、右半 `right` 的图片，`frames` 帧，带方向标记。
        @discardableResult
        static func draw(_ url: URL, _ w: Int, _ h: Int, _ left: CGColor, _ right: CGColor, type: UTType = .png,
                         orientation: Int = 1, frames: Int = 1) throws -> URL {
            let ctx = try #require(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            for (x, color) in [(0, left), (w / 2, right)] {
                ctx.setFillColor(color)
                ctx.fill(CGRect(x: x, y: 0, width: w / 2, height: h))
            }
            try save(try #require(ctx.makeImage()), url, type, orientation: orientation, frames: frames)
            return url
        }

        static func save(_ image: CGImage, _ url: URL, _ type: UTType, orientation: Int = 1, frames: Int = 1) throws {
            let out = try #require(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, frames, nil))
            let properties = [kCGImagePropertyOrientation: orientation] as CFDictionary
            for _ in 0..<frames { CGImageDestinationAddImage(out, image, properties) }
            try #require(CGImageDestinationFinalize(out))
        }

        /// 640×360 的 RGBA 里一块（避开边缘）的平均颜色。
        static func color(_ p: [UInt8], _ r: CGRect) -> [Double] {
            var sum = [0.0, 0, 0], n = 0.0
            for y in Int(r.minY)..<Int(r.maxY) {
                for x in Int(r.minX)..<Int(r.maxX) {
                    for c in 0..<3 { sum[c] += Double(p[(y * 640 + x) * 4 + c]) }
                    n += 1
                }
            }
            return sum.map { $0 / n }
        }

        static func near(_ a: [Double], _ b: [Double], _ tolerance: Double = 6) -> Bool {
            zip(a, b).allSatisfy { abs($0 - $1) <= tolerance }
        }

        static func clip(_ id: String, _ asset: String, _ length: Double, at: Double = 0, scale: Int = 1000) -> Clip {
            Clip(id: id, asset: asset, sourceIn: 0, sourceOut: ticks(length), start: ticks(at), transform: Transform(scale: scale))
        }

        @Test func headersAreRegisteredUprightAndBadOnesRefused() async throws {
            let dir = try Env.scratch("still-info")
            defer { try? FileManager.default.removeItem(at: dir) }
            func file(_ name: String) -> URL { dir.appendingPathComponent(name) }
            for (name, type) in [("a.PNG", UTType.png), ("b.jpg", .jpeg), ("c.heic", .heic)] {
                let m = try await MediaProbe.info(try Self.draw(file(name), 64, 48, Self.red, Self.blue, type: type, orientation: 6))
                #expect(m.still && !m.hasAudio && m.frameDuration == 0 && m.duration == 3 * second, "\(name)")
                #expect(m.width == 48 && m.height == 64 && m.rotation == 0, "\(name)：\(m.width)×\(m.height)")
            }
            // 一位灰度，8000 高：宽 8000 正好 6400 万像素，再宽 8 列就超。
            func huge(_ w: Int) throws -> URL {
                let rows = try #require(CGDataProvider(data: Data(count: w / 8 * 8000) as CFData))
                let image = try #require(CGImage(width: w, height: 8000, bitsPerComponent: 1, bitsPerPixel: 1, bytesPerRow: w / 8,
                                                 space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [], provider: rows,
                                                 decode: nil, shouldInterpolate: false, intent: .defaultIntent))
                try Self.save(image, file("\(w).png"), .png)
                return file("\(w).png")
            }
            #expect(try await MediaProbe.info(try huge(8000)).width == 8000)
            try Data("不是图片".utf8).write(to: file("文字.png"))
            for (url, why) in [(try huge(8008), "超过 6400 万像素"), (file("文字.png"), "不是能读的图片"), (file("没有.jpg"), "不是能读的图片"),
                               (try Self.draw(file("多帧.png"), 8, 8, Self.red, Self.blue, frames: 2), "2 帧的多帧图"),
                               (try Self.draw(file("动图.gif"), 8, 8, Self.red, Self.blue, type: .gif), "只支持 PNG、JPEG、HEIC")] {
                let error = await #expect(throws: MediaError.self) { try await MediaProbe.info(url) }
                #expect(error?.description.contains(why) == true, "\(url.lastPathComponent)：\(String(describing: error))")
            }
        }

        /// 贴纸（左半红、右半透明）缩到一半盖在灰视频上：红的地方是图，透明的地方和没有贴纸时一样。导出的成片同一刻也一样。
        /// 撤销后图没了，重做回来。
        @Test func transparentStickerOverVideo() async throws {
            let dir = try Env.scratch("still-sticker")
            defer { try? FileManager.default.removeItem(at: dir) }
            let engine = try Engine.open(dir.appendingPathComponent("project.db").path)
            let sticker = try Self.draw(dir.appendingPathComponent("贴纸.png"), 320, 180, Self.red, Self.clear)
            for (id, url) in [("g", try await BlendTests.solid("808080", in: dir)), ("p", sticker)] {
                _ = try await engine.perform(try await MediaProbe.importAsset(id: id, path: url.path), actor: "media-tests")
            }
            _ = try await engine.perform(InsertClip(track: "v1", clip: Self.clip("a", "g", 1)), actor: "media-tests")
            let grabber = FrameGrabber()
            func shown() async throws -> [UInt8] { try rgba(try await BlendTests.grab(await engine.document(), 0.5, grabber)) }
            let left = CGRect(x: 170, y: 100, width: 140, height: 160), right = CGRect(x: 330, y: 100, width: 140, height: 160)
            let plain = try await shown()
            _ = try await engine.perform(InsertClip(track: "v2", clip: Self.clip("s", "p", 1, scale: 500)), actor: "media-tests")
            let covered = try await shown()
            #expect(Self.near(Self.color(covered, left), Self.redRGB), "\(Self.color(covered, left))")
            #expect(Self.near(Self.color(covered, right), Self.color(plain, right), 1) && Self.color(plain, right)[1] > 100)
            let out = dir.appendingPathComponent("out.mov")
            _ = try await Exporter().export(await engine.document(), to: out)
            let exported = try await grayFrame(out, at: 0.5, size: BlendTests.size)
            let grabbed = try gray(try await BlendTests.grab(await engine.document(), 0.5, grabber), size: BlendTests.size)
            #expect(meanDiff(exported, grabbed, in: BlendTests.whole, width: 640) < 2)
            _ = try await engine.undo(actor: "media-tests")
            #expect(try await shown() == plain)
            _ = try await engine.redo(actor: "media-tests")
            #expect(try await shown() == covered)
            await engine.close()
        }

        /// 存着是横的、标记要顺时针转 90 度的 JPEG（左红右蓝）：摆正后上红下蓝，竖着放进画布。只有静图和文字的时间线：取帧、
        /// 预览、导出出的是同一帧，合起来 100 多帧，照片、贴纸各解一次。
        @MainActor @Test func uprightPhotoAloneIsDecodedOnce() async throws {
            let dir = try Env.scratch("still-photo")
            defer { try? FileManager.default.removeItem(at: dir) }
            let photo = try Self.draw(dir.appendingPathComponent("照片.jpg"), 1280, 640, Self.red, Self.blue, type: .jpeg, orientation: 6)
            let sticker = try Self.draw(dir.appendingPathComponent("贴纸.png"), 64, 64, Self.clear, Self.clear)
            var doc = try await document([], assets: ["j": photo, "p": sticker], titles: [
                ("v1", Self.clip("a", "j", 10.0 / 3)), ("v2", Self.clip("s", "p", 10.0 / 3, scale: 300)), ("v3", title("t", "字", at: 0, length: 3))])
            #expect(doc.renderCanvas?.width == 640 && doc.renderCanvas?.height == 1280)
            _ = try SetCanvas(width: 640, height: 360, frameDuration: FrameDuration(value: 1, timescale: 30)).apply(to: &doc)
            let catalog = SourceCatalog()
            let grabbed = try await BlendTests.grab(doc, 1, FrameGrabber(catalog: catalog))
            let p = try rgba(grabbed), strip = CGRect(x: 235, y: 0, width: 170, height: 170)   // 180 宽的竖图居中
            #expect(Self.near(Self.color(p, strip.insetBy(dx: 0, dy: 10)), Self.redRGB))
            #expect(Self.near(Self.color(p, CGRect(x: 235, y: 190, width: 170, height: 60)), Self.blueRGB))
            #expect(Self.near(Self.color(p, CGRect(x: 10, y: 10, width: 200, height: 340)), [0, 0, 0], 2))
            let out = dir.appendingPathComponent("out.mov")
            let r = try await Exporter(catalog: catalog).export(doc, to: out)
            #expect(r.videoFrames == 100 && r.duration == ticks(10.0 / 3))
            let preview = PreviewController()
            try await preview.load(try await CompositionBuilder(catalog: catalog).build(doc), at: second)
            let previewed = try srgbGray(try #require(preview.currentFrame()), size: BlendTests.size)
            #expect(meanDiff(previewed, try srgbGray(grabbed, size: BlendTests.size), in: BlendTests.whole, width: 640) < 2)
            let exported = try await grayFrame(out, at: 1, size: BlendTests.size)
            #expect(meanDiff(exported, try gray(grabbed, size: BlendTests.size), in: BlendTests.whole, width: 640) < 2)
            #expect(catalog.stills.stats.decodes == 2)
        }

        /// 视频叠化到照片：窗口中点是两边各一半，窗口后全是照片；照片上的不透明度关键帧照画。
        @Test func dissolveAndKeyframesWorkLikeVideo() async throws {
            let dir = try Env.scratch("still-blend")
            defer { try? FileManager.default.removeItem(at: dir) }
            let photo = try Self.draw(dir.appendingPathComponent("照片.png"), 640, 360, Self.red, Self.red)
            var still = Self.clip("s", "p", 2, at: 1)
            still.transition = Transition(kind: .dissolve, duration: ticks(0.4))
            still.keys[.opacity] = [Keyframe(t: second, v: 1000, curve: .linear), Keyframe(t: 2 * second, v: 0, curve: .linear)]
            let doc = try await document([], assets: ["g": try await BlendTests.solid("0000FF", in: dir), "p": photo],
                                         titles: [("v1", Self.clip("a", "g", 1)), ("v1", still)])
            let grabber = FrameGrabber(), middle = CGRect(x: 100, y: 100, width: 400, height: 160)
            func shown(_ t: Double) async throws -> [Double] {
                Self.color(try rgba(try await BlendTests.grab(doc, t, grabber)), middle)
            }
            let (mid, after, fading) = (try await shown(1), try await shown(1.6), try await shown(2.5))
            #expect(mid[0] > 80 && mid[0] < 190 && mid[2] > 80 && mid[2] < 240, "\(mid)")
            #expect(Self.near(after, Self.redRGB) && fading[0] > 80 && fading[0] < 190, "\(after) \(fading)")
        }

        /// 组装前换了文件：和视频一样报找不回。组装以后、画之前换的：报原片变了，不进缓存。
        @Test func replacedFilesAreRefused() async throws {
            let dir = try Env.scratch("still-swap")
            defer { try? FileManager.default.removeItem(at: dir) }
            let photo = try Self.draw(dir.appendingPathComponent("照片.png"), 640, 360, Self.red, Self.red)
            let doc = try await document([], assets: ["p": photo], titles: [("v1", Self.clip("s", "p", 1))])
            let catalog = SourceCatalog()
            let art = try await AssetLocator(catalog: catalog).still(Self.clip("s", "p", 1), in: doc, canvas: BlendTests.size)
            try Self.draw(photo, 320, 320, Self.blue, Self.blue)
            let late = #expect(throws: MediaError.self) { try art.image() }
            #expect(late?.description.contains("原片变了") == true && catalog.stills.stats == (0, 0))
            let early = await #expect(throws: MediaError.self) { try await CompositionBuilder().build(doc) }
            #expect(early?.description.contains("登记的路径上的文件换了") == true)
        }

        /// 解多大：等比放进画布，乘最大的缩放（往上取 2 的整数次幂），不超过原图和 4096。缓存满了丢最久没画的。
        @Test func decodedSizeAndCacheAreBounded() async throws {
            let dir = try Env.scratch("still-cache")
            defer { try? FileManager.default.removeItem(at: dir) }
            var photo = try await MediaProbe.info(try Self.draw(dir.appendingPathComponent("a.png"), 64, 48, Self.red, Self.red))
            (photo.width, photo.height) = (8000, 6000)
            let hd = CGSize(width: 1920, height: 1080)
            var growing = Self.clip("a", "p", 3)
            growing.keys[.scale] = [Keyframe(t: 0, v: 500, curve: .linear), Keyframe(t: second, v: 1500, curve: .linear)]
            let sides = [Self.clip("a", "p", 3), Self.clip("a", "p", 3, scale: 400), growing, Self.clip("a", "p", 3, scale: 9000)]
                .map { StillArtwork.side($0, photo, canvas: hd) }
            #expect(sides == [1440, 720, 2880, 4096])
            (photo.width, photo.height) = (64, 48)
            #expect(StillArtwork.side(growing, photo, canvas: hd) == 64)

            let cache = StillCache(limit: 64 * 48 * 4 * 2)
            var arts: [StillArtwork] = []
            for k in 0..<3 {
                let url = try Self.draw(dir.appendingPathComponent("\(k).png"), 64, 48, Self.red, [Self.red, Self.blue, Self.clear][k])
                let asset = try await MediaProbe.importAsset(id: "\(k)", path: url.path).asset
                arts.append(StillArtwork(Self.clip("c", "\(k)", 1), asset, at: url, canvas: hd, cache: cache))
            }
            for k in [0, 1, 0, 2, 0, 1] { _ = try arts[k].image() }   // 放 2 时丢 1，再画 1 要重解
            #expect(cache.stats.decodes == 4 && cache.stats.bytes == cache.limit)
        }
    }
}
