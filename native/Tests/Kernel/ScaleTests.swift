// 单条命令在内存里的耗时不随文档变大而上涨（不变量第 1 条）：1 万个片段和 10 个片段比中位数，
// 判据是倍数，不是绝对毫秒。两份文档交替跑同一种随机负载，机器忙闲对两边一样。
import Foundation
import Kernel
import Testing

@Suite struct ScaleTests {
    /// 用随机负载造一份约 `clips` 个片段的文档（不经日志，只在内存里套命令）。
    static func grow(to clips: Int, seed: UInt64) throws -> (Document, Int64, SplitMix64) {
        var doc = Document()
        var rng = SplitMix64(seed: seed)
        var seq: Int64 = 0
        while doc.clipCount < clips {
            seq += 1
            let command: any EditCommand = doc.assets.count < Workload.assets
                ? Workload.next(for: doc, seq: seq, rng: &rng)
                : Workload.insert(doc, seq: seq, rng: &rng)
            _ = try command.apply(to: &doc)
        }
        return (doc, seq, rng)
    }

    /// 套 `rounds` 条随机命令（片段数保持在目标上下），返回每条 `apply` 的纳秒数。生成命令不计时。
    static func measure(_ doc: inout Document, seq: inout Int64, rng: inout SplitMix64, around clips: Int) throws
        -> UInt64 {
        seq += 1
        let command = Workload.next(for: doc, seq: seq, rng: &rng, minClips: clips - 5, maxClips: clips + 5)
        let t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        _ = try command.apply(to: &doc)
        return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0
    }

    @Test func commandCostDoesNotGrowWithDocumentSize() throws {
        var (small, smallSeq, smallRNG) = try Self.grow(to: 10, seed: 1)
        var (large, largeSeq, largeRNG) = try Self.grow(to: 10_000, seed: 2)
        var a: [UInt64] = [], b: [UInt64] = []
        for _ in 0..<400 {
            a.append(try Self.measure(&small, seq: &smallSeq, rng: &smallRNG, around: 10))
            b.append(try Self.measure(&large, seq: &largeSeq, rng: &largeRNG, around: 10_000))
        }
        let ma = Double(a.sorted()[a.count / 2]) / 1000, mb = Double(b.sorted()[b.count / 2]) / 1000
        print("单条命令（内存里）中位：10 个片段 \(String(format: "%.1f", ma)) 微秒，1 万个 \(String(format: "%.1f", mb)) 微秒，"
              + "\(String(format: "%.1f", mb / ma)) 倍")
        #expect(mb <= ma * 10, "1 万个片段时单条命令的中位耗时超过 10 个片段时的 10 倍")
    }

    /// 拿着某一刻的文档跑很久（导出、后台渲染）：拿快照、`detached()`、放掉快照以后，1 万个片段的文档上编辑一次，
    /// 中位耗时和没拿过快照时一样（不超过 2 倍；实测 1.1～1.2 倍，拿着不放约 5 倍）。对照：快照拿着不放，编辑要整份复制，只打印不判。
    @Test func detachedSnapshotDoesNotSlowTheNextEdit() throws {
        var (doc, seq, rng) = try Self.grow(to: 10_000, seed: 3)
        let first = doc.detached()
        #expect(first == doc && first.clipCount == doc.clipCount)
        #expect(first.tracks.allSatisfy { first.clip($0.clips.last?.id ?? "")?.clip == $0.clips.last })
        var plain: [UInt64] = [], detached: [UInt64] = [], held: [UInt64] = []
        for _ in 0..<200 {
            plain.append(try Self.measure(&doc, seq: &seq, rng: &rng, around: 10_000))
            let copy = { let snapshot = doc; return snapshot.detached() }()
            try withExtendedLifetime(copy) {
                detached.append(try Self.measure(&doc, seq: &seq, rng: &rng, around: 10_000))
            }
            let kept = doc
            try withExtendedLifetime(kept) { held.append(try Self.measure(&doc, seq: &seq, rng: &rng, around: 10_000)) }
        }
        func median(_ xs: [UInt64]) -> Double { Double(xs.sorted()[xs.count / 2]) / 1000 }
        let (mp, md, mh) = (median(plain), median(detached), median(held))
        print("1 万个片段编辑一次中位：没拿快照 \(String(format: "%.1f", mp)) 微秒，detached 后 \(String(format: "%.1f", md))，"
              + "拿着快照不放 \(String(format: "%.1f", mh))")
        #expect(md <= mp * 2, "detached() 以后内核的下一次编辑仍然变慢：快照没放干净或副本和内核共用存储")
    }

    /// 一条轨道上一次波纹删掉一大段、再撤销：按片段平均的耗时不随段长上涨（一趟挪位、一趟归并），
    /// 逐个删、逐个插会随段长平方涨。比 1000 个里删 500 和 1 万个里删 5000，每个片段的耗时不超过 3 倍。
    @Test func bigRippleDeleteIsOnePass() throws {
        func perClip(_ n: Int) throws -> Double {
            var doc = try withAsset()
            _ = try importAsset("long", duration: Ticks(n) * second).apply(to: &doc)
            for i in 0..<n {
                _ = try InsertClip(track: "v1", clip: clip("c\(i)", start: Ticks(i) * second, length: second,
                                                          sourceIn: Ticks(i) * second, asset: "long")).apply(to: &doc)
            }
            var best = UInt64.max
            for round in 0..<3 {
                let t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                let diff = try RippleDelete(start: Ticks(n / 4) * second, end: Ticks(3 * n / 4) * second,
                                            newID: "r\(round)").apply(to: &doc)
                try diff.inverted().apply(to: &doc)
                best = min(best, clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0)
            }
            #expect(doc.clipCount == n)
            return Double(best) / Double(n / 2)
        }
        let small = try perClip(1000), large = try perClip(10_000)
        print("波纹删一半再撤销，每个片段：1000 个时 \(String(format: "%.0f", small)) 纳秒，"
              + "1 万个时 \(String(format: "%.0f", large)) 纳秒")
        #expect(large <= small * 3, "大段波纹删除按片段平均的耗时随段长上涨")
    }
}
