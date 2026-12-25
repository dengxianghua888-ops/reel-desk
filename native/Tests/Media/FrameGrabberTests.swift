// 取画面（给 Agent 看一眼、存封面）和素材缓存的淘汰。
import CoreGraphics
import Foundation
import ImageIO
import Kernel
import Media
import Testing

extension MediaTests {
    @Suite struct FrameGrabberTests {
        @Test func scaledJPEGAndPNGAndBlackInGaps() async throws {
            let doc = try await document([("v1", "a", "k", 1.0, 3.0, 0), ("v1", "b", "k", 4.0, 5.0, 2.5)],
                                         assets: ["k": Sample.fourK])
            let grabber = FrameGrabber()
            let jpeg = try await grabber.frame(doc, at: ticks(1.0), maxDimension: 640)
            #expect(jpeg.mimeType == "image/jpeg" && jpeg.width == 640 && jpeg.height == 360)
            #expect(jpeg.data.prefix(2) == Data([0xFF, 0xD8]))
            #expect(try luma(jpeg.data) > 40)
            let png = try await grabber.frame(doc, at: ticks(3.0), maxDimension: 320, format: .png)
            #expect(png.mimeType == "image/png" && png.width == 320 && png.height == 180)
            #expect(png.data.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]))
            let gap = try await grabber.frame(doc, at: ticks(2.2), maxDimension: 640)   // 2.0–2.5 秒是空档
            #expect(gap.width == 640 && gap.height == 360)
            #expect(try luma(gap.data) < 20)
            let past = try await grabber.frame(doc, at: ticks(99), maxDimension: 320)   // 超出时间线取最后一帧
            #expect(past.width == 320)
            await #expect(throws: MediaError.self) { try await grabber.frame(Document(), at: 0, maxDimension: 320) }
        }

        @Test func catalogDropsLeastRecentlyUsed() async throws {
            let catalog = SourceCatalog(capacity: 2)
            let edit = try await Sample.edit.url(), rotated = try await Sample.rotated.url(), hlg = try await Sample.hlg.url()
            _ = try await catalog.source(edit)
            _ = try await catalog.source(rotated)
            _ = try await catalog.source(edit)   // edit 变成最近用过的
            _ = try await catalog.source(hlg)    // 丢 rotated
            #expect(await catalog.count == 2)
            let kept = try await catalog.source(edit)
            #expect(kept.url == edit)
            await catalog.removeAll()
            #expect(await catalog.count == 0)
        }

        /// 同一个路径换了文件：带新身份取，重新打开；带旧身份或不带，照旧用缓存。
        @Test func catalogReopensWhenTheFileIdentityChanges() async throws {
            let catalog = SourceCatalog()
            let path = try Env.scratch("relink").appendingPathComponent("片.mov")
            try FileManager.default.copyItem(at: try await Sample.edit.url(), to: path)
            let before = try await catalog.source(path, version: "1")
            try FileManager.default.removeItem(at: path)
            try FileManager.default.copyItem(at: try await Sample.rotated.url(), to: path)
            #expect(try await catalog.source(path, version: "1").displaySize == before.displaySize)
            let after = try await catalog.source(path, version: "2"), count = await catalog.count
            #expect(after.displaySize != before.displaySize && count == 1)
        }
    }
}

/// 编码好的图片的平均亮度（0–255）。
func luma(_ data: Data) throws -> Double {
    let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
    let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    let w = 32, h = 18
    var pixels = [UInt8](repeating: 0, count: w * h)
    pixels.withUnsafeMutableBytes { buf in
        let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        ctx?.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    }
    return Double(pixels.reduce(0) { $0 + Int($1) }) / Double(pixels.count)
}
