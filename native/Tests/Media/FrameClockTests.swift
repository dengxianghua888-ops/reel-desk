// 段的真起止挪到哪儿（FrameClock）：合成网格的格点精确到整数；单轨直读挪到源片下一帧，查不到帧表的素材不在片段中间切。
// 不碰媒体文件。
import CoreMedia
import Foundation
import Kernel
@testable import Media
import Testing

extension MediaTests {
    @Suite struct FrameClockTests {
        /// 网格的格点：t 正好在格点上取它自己，差一个 flick 取下一个；时间线很长（t × 时间刻度超过 64 位）也精确。
        /// 格点不是整 flick 时（29.97 帧每秒），不晚于格点的最后一个 flick 取这个格点，再晚一个 flick 取下一个。
        @Test func gridIndexIsExact() {
            let pal = CMTime(value: 1_000_000, timescale: 25_000_000)   // 25 帧每秒，一帧正好 28,224,000 flick
            let k: Int64 = 3_000_000   // 约 33 小时；t × 时间刻度约 2 × 10²¹，超过 64 位
            let onGrid = k * 28_224_000
            #expect(FrameClock.index(atOrAfter: onGrid, pal) == k)
            #expect(FrameClock.index(atOrAfter: onGrid + 1, pal) == k + 1)
            #expect(FrameClock.index(atOrAfter: onGrid - 1, pal) == k)
            #expect(FrameClock.time(k, pal) == CMTime(value: k * 1_000_000, timescale: 25_000_000))
            let ntsc = CMTime(value: 1_000_000, timescale: 29_970_000)
            for k: Int64 in 1..<3000 {
                let num = k * 1_000_000 * TimeBase.perSecond, den: Int64 = 29_970_000   // 第 k 个格点 = num / den flick
                let floor = num / den   // 不晚于格点的最后一个整 flick
                #expect(FrameClock.index(atOrAfter: floor, ntsc) == k && FrameClock.index(atOrAfter: floor + 1, ntsc) == k + 1, "\(k)")
            }
        }

        /// 帧长换 CMTime 先约到最简：没约分的旧帧长（分母超过 32 位）也换得对，和 flick 的换法（FrameDuration.ticks）对得上。
        @Test func frameDurationToCMTime() {
            #expect(MediaTime.cmTime(FrameDuration(value: 1_000_000_000_000, timescale: 30_000_000_000_000)) == CMTime(value: 1, timescale: 30))
            let ntsc = MediaTime.cmTime(FrameDuration(value: 1_001_000_000_000, timescale: 30_000_000_000_000))
            #expect(ntsc.value == 1001 && ntsc.timescale == 30000)
            for (v, t) in [(1001, 24000), (1, 24), (1, 25), (1001, 30000), (1, 30), (1, 50), (1001, 60000), (1, 60)] {
                let fd = FrameDuration(value: Int64(v) * 7, timescale: Int64(t) * 7)
                #expect(MediaTime.ticks(MediaTime.cmTime(fd)) == fd.ticks, "\(v)/\(t)")
            }
        }

        /// 单轨直读，带画面的片段里：片段起点不挪；片段中间挪到源片下一帧（换到时间线上）；片段里没有下一帧了挪到片段末尾；
        /// 素材没有帧表时，片段中间一律挪到片段末尾（整段一块，不在中间切）。
        @Test func singleTrackMovesToTheNextSourceFrame() async throws {
            var doc = Document()
            try Diff(addedAssets: [SegmentPlanTests.asset("a"), SegmentPlanTests.asset("b", fingerprint: "1111111111111111")],
                     addedTrack: "v1").apply(to: &doc)
            try Diff(added: [Placed(track: "v1", clip: Clip(id: "x", asset: "a", sourceIn: ticks(1), sourceOut: ticks(3), start: 0)),
                             Placed(track: "v1", clip: Clip(id: "y", asset: "b", sourceIn: 0, sourceOut: ticks(2), start: ticks(2.5)))])
                .apply(to: &doc)
            let frames = stride(from: 0.0, to: 4.0, by: 0.4).map { ticks($0) }   // 源片每 0.4 秒一帧
            let clock = try await Self.clock(doc, video: ["a", "b"], tables: ["a": frames])
            func at(_ s: Double) -> Ticks { MediaTime.ticks(clock.next(ticks(s)))! }
            #expect(at(0) == 0)                       // 片段起点
            #expect(at(0.1) == ticks(1.2) - ticks(1))  // 源片 1.1 → 下一帧 1.2，时间线 0.2
            #expect(at(0.2) == ticks(0.2))            // 正好在帧上
            #expect(at(1.9) == ticks(2))              // 源片 2.9 之后的帧 3.2 超出出点：片段末尾
            #expect(at(3) == ticks(4.5))              // 素材 b 没有帧表：片段末尾
            #expect(at(9) == ticks(4.5))              // 时间线末尾之后
        }

        /// 源片开头有空编辑、入点早于第一帧（Codex 第五轮的例子）：组装把第一帧拉到片段起点、盖到它原来的终点，
        /// 第一帧原来的起点不是帧边界，片段中间的切点挪到第二帧。
        @Test func firstFrameStretchedOverALeadingEmptyEdit() async throws {
            var doc = Document()
            try Diff(addedAssets: [SegmentPlanTests.asset("a")], addedTrack: "v1").apply(to: &doc)
            try Diff(added: [Placed(track: "v1", clip: Clip(id: "x", asset: "a", sourceIn: 0, sourceOut: ticks(1), start: ticks(2)))])
                .apply(to: &doc)
            let frames = stride(from: 0.05, to: 1.0, by: 0.05).map { ticks($0) }   // 第一帧在 0.05 秒
            let clock = try await Self.clock(doc, video: ["a"], tables: ["a": frames])
            func at(_ s: Double) -> Ticks { MediaTime.ticks(clock.next(ticks(s)))! }
            #expect(at(2) == ticks(2))
            #expect(at(2.005) == ticks(2.1))   // 不是 2.05
            #expect(at(2.05) == ticks(2.1))
            #expect(at(2.12) == ticks(2.15))
        }

        /// 单轨直读，画面空档里（Codex 的例子：画面 0–1 秒，声音到 20 秒）：空档起点不挪；空档中间（声音片段的起止、
        /// 声音按 10 秒切的切点）挪到空档末尾（空档一段一帧黑场；有标题的时间线走合成器，不在这里）。只有声音的素材
        /// 放在视频轨上也算空档。
        @Test func gapCutsMoveToTheNextBlackFrame() async throws {
            var doc = Document()
            try Diff(addedAssets: [SegmentPlanTests.asset("a"), SegmentPlanTests.asset("s", fingerprint: "2222222222222222")],
                     addedTrack: "v1").apply(to: &doc)
            try Diff(added: [Placed(track: "v1", clip: Clip(id: "x", asset: "a", sourceIn: 0, sourceOut: ticks(1), start: 0)),
                             Placed(track: "v1", clip: Clip(id: "y", asset: "s", sourceIn: 0, sourceOut: ticks(3), start: ticks(4))),
                             Placed(track: "v1", clip: Clip(id: "z", asset: "a", sourceIn: 0, sourceOut: ticks(1), start: ticks(9)))])
                .apply(to: &doc)
            try Diff(addedTrack: "a1", added: [Placed(track: "a1", clip: Clip(id: "m", asset: "s", sourceIn: 0, sourceOut: ticks(20), start: 0))])
                .apply(to: &doc)
            let clock = try await Self.clock(doc, video: ["a"], tables: ["a": stride(from: 0.0, to: 2.0, by: 0.04).map { ticks($0) }])
            func at(_ s: Double) -> Ticks { MediaTime.ticks(clock.next(ticks(s)))! }
            #expect(at(1) == ticks(1))     // 空档起点：黑场从这里起
            #expect(at(4) == ticks(9))     // 视频轨上只有声音的片段起点：还在空档 [1, 9) 里，挪到空档末尾
            #expect(at(7) == ticks(9))
            #expect(at(10) == ticks(10))   // 空档 [10, 20) 起点
            #expect(at(12.5) == ticks(20)) // 空档中间：挪到时间线末尾
            #expect(at(15) == ticks(20))
            let plan = SegmentPlan(doc)
            let cuts = Set(plan.segments.map { MediaTime.ticks(clock.next($0.start))! })
            #expect(cuts == Set([0, 1, 9, 10].map { ticks($0) }), "\(cuts.sorted())")
        }

        static func clock(_ doc: Document, video: Set<String>, tables: [String: [Ticks]]) async throws -> FrameClock {
            let layout = RenderLayout(composed: false, canvas: nil)
            return try await FrameClock.make(doc, layout: layout, hasVideo: { video.contains($0) }, frameStarts: { tables[$0] })
        }
    }
}
