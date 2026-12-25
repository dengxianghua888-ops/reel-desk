// 入点 0、素材首帧不在 0（8 秒 4K 样片开头有 8 毫秒空编辑，首帧在 0.008 秒，手机和 ffmpeg 写的可变帧率片子常见）：
// 合成从片段起点就有画面；预览停在 0 一秒内出画、拖回 0 落定也出画；取画面不黑；
// 导出两条路都不缺帧、不多帧、开头不黑（纯剪切 ffmpeg 逐帧校验，重编码和它比）。另外停在空档里的预览不干等。
import AVFoundation
import CoreGraphics
import Foundation
import Kernel
import Media
import Testing

extension MediaTests {
    @Suite(.serialized) struct StartFrameTests {
        /// 第一段入点 0，第二段从中间接上（切点不在关键帧上）。
        static let pieces = [(0.0, 1.0), (3.41, 4.2)]

        func twoPieces() async throws -> Document {
            try await document([("v1", "a", "k", 0, 1.0, 0), ("v1", "b", "k", 3.41, 4.2, 1.0)], assets: ["k": Sample.fourK])
        }

        @Test func compositionShowsFirstFrameFromClipStart() async throws {
            let first = try #require(try await SourceCatalog().source(Sample.fourK).firstFrame)
            #expect(abs(first.start.seconds - 0.008) < 1e-6, "样片的前提：首帧晚 8 毫秒")
            let tl = try await CompositionBuilder().build(try await twoPieces())
            let track = try #require(try await tl.composition.loadTracks(withMediaType: .video).first)
            let head = try #require(try await track.load(.segments).first)
            // 首帧拉长盖住 0–0.008，到第二帧（原时间）为止；后面的帧时间不动，和声音对得上
            #expect(!head.isEmpty && head.timeMapping.target.start == .zero && head.timeMapping.target.end == first.end)
        }

        @MainActor @Test func previewAtZeroShowsFirstFrameQuickly() async throws {
            let tl = try await CompositionBuilder().build(try await twoPieces())
            let preview = PreviewController()
            let t0 = Date()
            try await preview.load(tl, at: 0)
            #expect(Date().timeIntervalSince(t0) < 1.0, "首帧 \(Date().timeIntervalSince(t0)) 秒")
            #expect(preview.currentTime == 0 && preview.currentFrame() != nil)
            preview.scrub(to: ticks(2.0))
            await preview.settle()
            let t1 = Date()
            preview.scrub(to: 0)
            await preview.settle()
            #expect(Date().timeIntervalSince(t1) < 1.0, "拖回 0 落定 \(Date().timeIntervalSince(t1)) 秒")
            #expect(preview.currentTime == 0 && preview.currentFrame() != nil)
        }

        /// 时间线开头是空档：那里没有画面，播放器不出帧，预览不干等到超时；挪到有画面的地方照常。
        @MainActor @Test func previewInGapDoesNotWait() async throws {
            let doc = try await document([("v1", "a", "k", 1.0, 2.0, 1.0)], assets: ["k": Sample.fourK])
            let tl = try await CompositionBuilder().build(doc)
            let preview = PreviewController()
            let t0 = Date()
            try await preview.load(tl, at: ticks(0.5))
            #expect(Date().timeIntervalSince(t0) < 1.0 && preview.currentFrame() == nil)
            preview.scrub(to: ticks(1.5))
            await preview.settle()
            #expect(preview.currentFrame() != nil)
        }

        @Test func grabAtZeroIsNotBlack() async throws {
            let shot = try await FrameGrabber().frame(try await twoPieces(), at: 0, maxDimension: 320, format: .png)
            #expect(try luma(shot.data) > 40)
        }

        /// 纯剪切用 ffmpeg 逐帧校验；重编码和它比：帧数一样（开头不多出一帧）、能播、开头不黑。
        @Test func exportFromInPointZeroKeepsEveryFrame() async throws {
            let dir = try Env.scratch("start")
            defer { try? FileManager.default.removeItem(at: dir) }
            let doc = try await twoPieces()
            let cut = dir.appendingPathComponent("cut.mov"), full = dir.appendingPathComponent("transcode.mov")
            let r = try await Exporter().export(doc, to: cut)
            #expect(r.path == .passthrough)
            let report = try await ffmpegCheck(cut, source: Sample.fourK, pieces: Self.pieces)
            expectCleanJoins(report, exact: true)
            expectAudioInPlace(report.audio)
            #expect(r.videoFrames == report.expected_frames, "纯剪切 \(r.videoFrames) 帧，应为 \(report.expected_frames)")
            let t = try await Exporter().export(doc, to: full, options: .init(mode: .transcode))
            #expect(t.videoFrames == report.expected_frames, "重编码 \(t.videoFrames) 帧，应为 \(report.expected_frames)")
            try await expectPlayable(full, duration: 1.0 + 0.79, frames: report.expected_frames)
            #expect(try await meanLuma(full, at: 0) > 40)
        }
    }
}
