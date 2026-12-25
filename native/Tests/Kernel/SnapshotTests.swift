// 快照：在旁路文件里，不挡前台；每 N 条一份、只留最近几份；写坏的、和日志对不上号的不用。
import Foundation
import Kernel
import Testing

/// 让后台快照停在「文件写好、还没换上」的地方，直到测试放行。不设超时：判据是结构上的（见下）。
final class SnapshotGate: @unchecked Sendable {
    private let entered = DispatchSemaphore(value: 0)
    private let release = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var first = true

    var probe: @Sendable (Int64) -> Void {
        { [self] _ in
            lock.lock()
            let isFirst = first
            first = false
            lock.unlock()
            guard isFirst else { return }
            entered.signal()
            release.wait()
        }
    }

    func waitUntilEntered() { entered.wait() }
    func open() { release.signal() }
}

@Suite struct SnapshotTests {
    /// 后台快照卡在半路（不放行就永远不完）时，前台照样一条接一条落盘。前台要是等快照（锁或刷盘），
    /// 这里就死锁，由快测的 90 秒看门狗判失败。不用计时判：盘慢只会让它慢，不会让它错。
    @Test func snapshotDoesNotBlockForeground() async throws {
        let path = try scratchDirectory("snapshot-gate") + "/p.sqlite"
        let gate = SnapshotGate()
        let engine = try Engine.open(path, options: StoreOptions(snapshotEvery: 10, snapshotProbe: gate.probe))
        try await Workload.run(engine, count: 10, seed: 5)
        gate.waitUntilEntered()
        var slowest = 0.0
        let n = Load.pick(quick: 20, nightly: 200)  // 都是 10 的倍数：最后一份快照正好在最后一条
        for _ in 0..<n {
            let t0 = Date()
            try await Workload.run(engine, count: 1, seed: UInt64(await engine.lastSeq))
            slowest = max(slowest, Date().timeIntervalSince(t0))
        }
        print("快照卡在半路时前台追加 \(n) 条，最慢 \(String(format: "%.2f", slowest * 1000)) 毫秒")
        gate.open()
        #expect(await engine.waitForSnapshots() == nil)
        let expected = await engine.document()
        await engine.close()
        let reopened = try Engine.open(path, options: StoreOptions(snapshotEvery: 10))
        #expect(reopened.loadInfo == LoadInfo(snapshotSeq: Int64(10 + n), replayed: 0, lastSeq: Int64(10 + n)))
        #expect(await reopened.document() == expected)
        await reopened.close()
    }

    @Test func everyNKeepsTheNewestAndReplaysTheTail() async throws {
        let path = try scratchDirectory("snapshot") + "/p.sqlite"
        // 4.5 个间隔：出 4 份快照、留最近 2 份、重放半个间隔。快测每 10 条一份，夜跑每 100 条一份。
        let every = Load.pick(quick: 10, nightly: 100), count = every * 9 / 2
        let options = StoreOptions(snapshotEvery: every, keepSnapshots: 2)
        let engine = try Engine.open(path, options: options)
        try await Workload.run(engine, count: count, seed: 7)
        #expect(await engine.waitForSnapshots() == nil)
        let expected = await engine.document()
        await engine.close()
        #expect(snapshotFiles(path) == [3 * every, 4 * every].map { String(format: "%020ld.snap", $0) })
        let reopened = try Engine.open(path, options: options)
        #expect(await reopened.document() == expected)
        #expect(reopened.loadInfo == LoadInfo(snapshotSeq: Int64(4 * every), replayed: count - 4 * every,
                                              lastSeq: Int64(count)))
        await reopened.close()
        let (full, info) = try Engine.rebuild(path, useSnapshot: false)
        #expect(full == expected)
        #expect(info == LoadInfo(snapshotSeq: 0, replayed: count, lastSeq: Int64(count)))
    }

    /// 最新一份写坏了，用前一份；断电丢了日志尾巴、又写了同序号的新日志，旧快照对不上号，不用。
    @Test func brokenOrMismatchedSnapshotsAreSkipped() async throws {
        let path = try scratchDirectory("snapshot-bad") + "/p.sqlite"
        let options = StoreOptions(snapshotEvery: 10)
        let engine = try Engine.open(path, options: options)
        try await Workload.run(engine, count: 30, seed: 9)
        #expect(await engine.waitForSnapshots() == nil)
        await engine.close()
        let dir = path + "-snapshots/"
        let newest = dir + "00000000000000000030.snap"
        let saved = try #require(FileManager.default.contents(atPath: newest))
        try Data(saved.prefix(saved.count / 2)).write(to: URL(fileURLWithPath: newest))
        var reopened = try Engine.open(path, options: options)
        #expect(reopened.loadInfo.snapshotSeq == 20)
        await reopened.close()

        // 模拟断电丢了 26–30 条：快照 30 比日志新，打开时删掉；接着写 26 条起的新内容。
        try rawExec(path, "DELETE FROM journal WHERE seq > 25")
        try saved.write(to: URL(fileURLWithPath: newest))
        reopened = try Engine.open(path, options: options)
        #expect(!FileManager.default.fileExists(atPath: newest))
        try await Workload.run(reopened, count: 9, seed: 99)
        await reopened.close()
        // 旧的 30 号快照又冒出来（比如没删干净），序号不超过日志，但和第 30 条对不上号。
        try saved.write(to: URL(fileURLWithPath: newest))
        reopened = try Engine.open(path, options: options)
        #expect(reopened.loadInfo.snapshotSeq == 20)
        let (replayed, _) = try Engine.rebuild(path, mode: .command, useSnapshot: false)
        #expect(await reopened.document() == replayed)
        await reopened.close()
    }

    func snapshotFiles(_ path: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: path + "-snapshots")) ?? []).sorted()
    }
}
