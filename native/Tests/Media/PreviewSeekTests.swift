// 预览停下的帧就是该出的那一帧：精确定位不收配错源画面的帧（PreviewController.load 先等起始帧再定位），
// 新的 load 顶掉还在等的旧 load 时旧的按取消结束。和取画面（同一个合成器）比，标题的起止 0.1、0.4 秒两边都拖到。
import AVFoundation
import CoreMedia
import Foundation
import ImageIO
import Kernel
@testable import Media
import Testing

extension MediaTests {
    @Suite @MainActor struct PreviewSeekTests {
        static func titledDocument() async throws -> Document {
            try await document([("v1", "a", "e", 0.5, 2.5, 0)], assets: ["e": try await Sample.edit.url()],
                               titles: [("v2", TitleTests.sign)])
        }

        /// 预览当前帧和取画面在 `at` 秒那一帧的平均差（都按色彩管理画进 sRGB 灰度，640×360）。
        static func mismatch(_ preview: PreviewController, _ grabber: FrameGrabber, _ doc: Document, at: Double) async throws -> Double {
            let size = CGSize(width: 640, height: 360)
            let shown = try srgbGray(try #require(preview.currentFrame()), size: size)
            let png = try await grabber.frame(doc, at: ticks(at), maxDimension: 640, format: .png).data
            let grabbed = try srgbGray(try #require(CGImageSourceCreateWithData(png as CFData, nil).flatMap {
                CGImageSourceCreateImageAtIndex($0, 0, nil) }), size: size)
            return meanDiff(shown, grabbed, in: CGRect(origin: .zero, size: size), width: 640)
        }

        /// 同一个预览跨着标题的起止连着拖、每次停下：停下的帧都和取画面出的一样。
        @Test func scrubStopsOnTheSameFrameAsTheGrabber() async throws {
            let doc = try await Self.titledDocument()
            let preview = PreviewController()
            let grabber = FrameGrabber()
            try await preview.load(try await CompositionBuilder().build(doc), at: 0)
            for at in [0.05, 0.15, 0.38, 0.45, 0.09, 0.12, 0.42, 0.36, 0.6, 0.2, 0.02, 0.3, 0.5, 0.11] {
                preview.scrub(to: ticks(at))
                await preview.settle()
                let d = try await Self.mismatch(preview, grabber, doc, at: at)
                #expect(d < 2, "拖到 \(at) 秒停下：和取画面差 \(d)")
            }
        }

        /// 旧的 load 等起始帧时来了新的 load：旧的按取消结束，新的停在自己的帧上。
        @Test func newerLoadEndsTheOneStillWaitingForTheFirstFrame() async throws {
            let doc = try await Self.titledDocument()
            let old = try await CompositionBuilder().build(doc), new = try await CompositionBuilder().build(doc)
            let preview = PreviewController()
            var newer: Task<Void, any Error>?
            preview.firstFrameAvailableForTest = {
                if newer == nil {
                    newer = Task {
                        preview.firstFrameAvailableForTest = nil
                        try await preview.load(new, at: ticks(0.2))
                    }
                }
                return false
            }
            let first = Task { try await preview.load(old, at: ticks(1.5)) }
            let result = await first.result
            let nextLoad = try #require(newer, "旧的 load 必须进入起始帧等待")
            #expect(throws: CancellationError.self) { try result.get() }
            try await nextLoad.value
            #expect(try await Self.mismatch(preview, FrameGrabber(), doc, at: 0.2) < 2)
        }
    }
}
