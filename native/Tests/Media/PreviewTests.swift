// 预览：首帧 1 秒内、拖动只追最新位置且落在目标上、取当前帧。
// 读 4K 样片要解码，这一组单个约 1–2 秒。
import CoreGraphics
import Foundation
import Kernel
import Media
import Testing

extension MediaTests {
    @Suite(.serialized) @MainActor struct PreviewTests {
        func fourKTimeline() async throws -> ComposedTimeline {
            let doc = try await document([("v1", "a", "k", 1.0, 3.0, 0), ("v1", "b", "k", 4.2, 6.0, 2.0)],
                                         assets: ["k": Sample.fourK])
            return try await CompositionBuilder().build(doc)
        }

        @Test func firstFrameWithinOneSecond() async throws {
            let tl = try await fourKTimeline()
            let preview = PreviewController()
            let t0 = Date()
            try await preview.load(tl, at: ticks(2.5))
            let elapsed = Date().timeIntervalSince(t0)
            #expect(elapsed < 1.0, "首帧 \(elapsed) 秒")
            #expect(abs(MediaTime.seconds(preview.currentTime) - 2.5) < 0.001)
            let frame = try #require(preview.currentFrame())
            #expect(frame.width == 3840 && frame.height == 2160)
        }

        @Test func scrubChasesOnlyTheLatestTarget() async throws {
            let tl = try await fourKTimeline()
            let preview = PreviewController()
            try await preview.load(tl)
            let before = preview.seeksStarted
            var last = 0.0
            for i in 0..<60 {   // 一口气来 60 个位置，跨过 2.0 秒的刀口来回拖
                last = 0.3 + 3.2 * Double(i % 20) / 20 + (i >= 40 ? 0.017 : 0)
                preview.scrub(to: ticks(last))
                if i % 6 == 0 { await Task.yield() }
            }
            await preview.settle()
            let started = preview.seeksStarted - before
            #expect(started >= 1 && started < 60, "发了 \(started) 次定位")
            #expect(abs(MediaTime.seconds(preview.currentTime) - last) < 0.001)
            #expect(preview.currentFrame() != nil)
        }

        @Test func reloadAfterEditKeepsWorking() async throws {
            let edit = try await Sample.edit.url()
            let preview = PreviewController()
            let builder = CompositionBuilder()
            try await preview.load(try await builder.build(try await document([("v1", "a", "e", 0, 4, 0)], assets: ["e": edit])),
                                   at: ticks(3))
            let shorter = try await builder.build(try await document([("v1", "a", "e", 0, 2, 0)], assets: ["e": edit]))
            try await preview.load(shorter, at: ticks(3))   // 超过新时长：落在最后
            #expect(preview.currentTime < ticks(2))
            let frame = try #require(preview.currentFrame())
            #expect(frame.width == 640)
        }
    }
}
