// 量前台追加的耗时分布（正式计时跑 bench-append.sh）：先登记素材、造一份有 N 个片段的文档（不计时），再经 Engine
// 连追若干条随机命令，每条计时，看快照和检查点有没有在前台留下尖刺。前后各测一次静盘探针
// （同目录 200 次 4 KB write+fsync 的中位）。
//
//   kernel-tests --bench-append <目录> <条数> <快照间隔> <片段数>
import Foundation
import Kernel

enum AppendBench {
    static let flag = "--bench-append"

    static func main(_ args: [String]) async -> Int32 {
        guard args.count == 4, let count = Int(args[1]), let every = Int(args[2]), let clips = Int(args[3]) else {
            fputs("用法：kernel-tests \(flag) <目录> <条数> <快照间隔> <片段数>\n", stderr)
            return 64
        }
        let dir = args[0]
        let probeBefore = diskProbe(dir)
        do {
            let engine = try Engine.open(dir + "/bench.sqlite", options: StoreOptions(snapshotEvery: every))
            var rng = SplitMix64(seed: 42)
            for i in 1...Workload.assets {  // 负载的片段引用 a1…a3，没登记的素材放不进片段
                _ = try await engine.perform(ImportAsset(asset: Workload.asset("a\(i)")), actor: "bench")
            }
            while await engine.document().clipCount < clips {
                let command = Workload.insert(await engine.document(), seq: await engine.lastSeq + 1, rng: &rng)
                _ = try await engine.perform(command, actor: "bench")
            }
            _ = await engine.waitForSnapshots()
            let first = await engine.lastSeq + 1
            var nanos: [UInt64] = []
            nanos.reserveCapacity(count)
            for _ in 0..<count {
                let command = Workload.next(for: await engine.document(), seq: await engine.lastSeq + 1, rng: &rng,
                                            minClips: clips * 9 / 10, maxClips: clips * 11 / 10)
                let t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                _ = try await engine.perform(command, actor: "bench")
                nanos.append(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0)
            }
            let snapshotError = await engine.waitForSnapshots()
            await engine.close()
            let sorted = nanos.sorted()
            func ms(_ n: UInt64) -> String { String(format: "%.3f", Double(n) / 1e6) }
            func pct(_ p: Double) -> String { ms(sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))]) }
            let slowest = nanos.enumerated().sorted { $0.element > $1.element }.prefix(5).map { i, n in
                let seq = first + Int64(i)
                return "第 \(seq) 条 \(ms(n))（距上一个快照点 \(seq % Int64(every)) 条）"
            }
            print("""
                前台追加 \(count) 条（文档约 \(clips) 个片段，每 \(every) 条一份快照，共 \(count / every) 份）：\
                p50 \(pct(0.5)) / p95 \(pct(0.95)) / p99 \(pct(0.99)) / 最慢 \(ms(sorted.last ?? 0)) 毫秒；\
                超 1 毫秒 \(nanos.filter { $0 > 1_000_000 }.count) 条，超 5 毫秒 \(nanos.filter { $0 > 5_000_000 }.count) 条。
                最慢五条：\(slowest.joined(separator: "；"))
                快照：\(snapshotError ?? "都写成了")
                静盘探针（4 KB write+fsync 中位）：开头 \(probeBefore) 毫秒，结尾 \(diskProbe(dir)) 毫秒
                """)
            return 0
        } catch {
            fputs("bench：\(error)\n", stderr)
            return 1
        }
    }

    /// 200 次 4 KB write+fsync 的中位，毫秒。
    static func diskProbe(_ dir: String) -> String {
        let path = dir + "/probe.bin"
        let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard fd >= 0 else { return "打不开" }
        defer {
            close(fd)
            unlink(path)
        }
        let block = [UInt8](repeating: 7, count: 4096)
        var samples: [UInt64] = []
        for i in 0..<200 {
            let t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            guard pwrite(fd, block, block.count, off_t(i * 4096)) == block.count, fsync(fd) == 0 else { return "写失败" }
            samples.append(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0)
        }
        return String(format: "%.3f", Double(samples.sorted()[100]) / 1e6)
    }
}
