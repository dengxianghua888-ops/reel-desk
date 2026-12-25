// 引擎：追加、重开、按名字追加、不合法的命令什么也不写、并发调用串行有序、库被改坏能发现。
import Foundation
import Kernel
import Testing

@Suite struct EngineTests {
    @Test func performThenReopen() async throws {
        let path = try scratchDirectory("reopen") + "/p.sqlite"
        let expected: Document
        do {
            let engine = try Engine.open(path)
            _ = try await engine.perform(importAsset(), actor: "user")
            let r1 = try await engine.perform(InsertClip(track: "v1", clip: clip("a", start: 0, length: 4 * second)),
                                              actor: "user")
            let r2 = try await engine.perform(SplitClip(clip: "a", at: second, newID: "b"), actor: "agent:claude")
            #expect(r1.seq == 2 && r2.seq == 3)
            #expect(r2.diff.hasPrefix(#"{"a":[{"c":{"asset":"a1","id":"a","in":0,"out":705600000"#))
            expected = await engine.document()
            await engine.close()
        }
        let engine = try Engine.open(path)
        #expect(await engine.document() == expected)
        #expect(await engine.lastSeq == 3)
        #expect(engine.loadInfo == LoadInfo(snapshotSeq: 0, replayed: 3, lastSeq: 3))
        let entries = try await engine.entries(after: 0, limit: 10)
        #expect(entries.map(\.name) == ["import_asset", "insert_clip", "split_clip"])
        #expect(entries.map(\.actor) == ["user", "user", "agent:claude"])
        #expect(entries.last?.params == #"{"at":705600000,"clip":"a","newID":"b"}"#)
        #expect(try await engine.entries(after: 3, limit: 10).isEmpty)
        await engine.close()
        await #expect(throws: KernelError.self) {
            try await engine.perform(DeleteClip(clip: "a", ripple: false), actor: "user")
        }
    }

    @Test func invalidCommandWritesNothing() async throws {
        let engine = try Engine.open(try scratchDirectory("invalid") + "/p.sqlite")
        _ = try await engine.perform(importAsset(), actor: "user")
        _ = try await engine.perform(InsertClip(track: "v1", clip: clip("a", start: 0, length: 4 * second)),
                                     actor: "user")
        let before = await engine.document()
        await #expect(throws: KernelError.self) {
            try await engine.perform(SplitClip(clip: "a", at: 9 * second, newID: "b"), actor: "user")
        }
        await #expect(throws: KernelError.self) {
            try await engine.perform(SplitClip(clip: "a", at: second, newID: "b"), actor: "")
        }
        #expect(await engine.document() == before)
        #expect(try await engine.entries(after: 0, limit: 10).count == 2)
        // 失败之后还能接着写。
        #expect(try await engine.perform(SplitClip(clip: "a", at: second, newID: "b"), actor: "user").seq == 3)
        await engine.close()
    }

    @Test func performByNameGoesThroughRegistry() async throws {
        let engine = try Engine.open(try scratchDirectory("byname") + "/p.sqlite")
        _ = try await engine.perform(importAsset(), actor: "user")
        let params = Data(#"{"track":"v1","clip":{"start":0,"out":100,"in":0,"asset":"a1","id":"a"}}"#.utf8)
        #expect(try await engine.perform(name: "insert_clip", params: params, actor: "agent:codex").seq == 2)
        // 入库的是规范格式：键排好序。
        #expect(try await engine.entries(after: 1, limit: 1).first?.params
                    == #"{"clip":{"asset":"a1","id":"a","in":0,"out":100,"start":0},"track":"v1"}"#)
        await #expect(throws: KernelError.unknownCommand("rotate")) {
            try await engine.perform(name: "rotate", params: Data("{}".utf8), actor: "agent:codex")
        }
        await #expect(throws: KernelError.self) {
            try await engine.perform(name: "split_clip", params: Data("{bad".utf8), actor: "agent:codex")
        }
        #expect(await engine.lastSeq == 2)
        await engine.close()
    }

    /// 一批任务（快测 50 个，夜跑 200 个）同时调用：回执序号不重不漏，日志顺序就是回执顺序，每条日志
    /// 都是那个任务提交的命令。
    @Test func concurrentCallsAreSerialized() async throws {
        let path = try scratchDirectory("concurrent") + "/p.sqlite"
        let engine = try Engine.open(path)
        _ = try await engine.perform(importAsset(), actor: "user")
        let n = Load.pick(quick: 50, nightly: 200)
        let receipts = try await withThrowingTaskGroup(of: (Int, Receipt).self) { group in
            for i in 0..<n {
                group.addTask {
                    let command = InsertClip(track: "t\(i % 4)", clip: clip("k\(i)", start: Ticks(i) * second,
                                                                            length: second))
                    return (i, try await engine.perform(command, actor: "task\(i)"))
                }
            }
            return try await group.reduce(into: [Int64: Int]()) { $0[$1.1.seq] = $1.0 }
        }
        #expect(receipts.keys.sorted() == (2...Int64(n + 1)).map { $0 })
        let entries = try await engine.entries(after: 1, limit: n + 1)
        #expect(entries.map(\.seq) == (2...Int64(n + 1)).map { $0 })
        for e in entries {
            let i = try #require(receipts[e.seq])
            #expect(e.actor == "task\(i)" && e.params.contains(#""id":"k\#(i)""#))
        }
        #expect(await engine.document().clipCount == n)
        await engine.close()
        let (replayed, _) = try Engine.rebuild(path, mode: .command, useSnapshot: false)
        let reopened = try Engine.open(path)
        #expect(await reopened.document() == replayed)
        await reopened.close()
    }

    @Test func tamperedDiffIsDetected() async throws {
        let path = try scratchDirectory("tamper") + "/p.sqlite"
        let engine = try Engine.open(path)
        try await Workload.run(engine, count: 40, seed: 3)
        await engine.close()
        try rawExec(path, "UPDATE journal SET diff = (SELECT diff FROM journal WHERE seq = 20) WHERE seq = 30", durable: false)
        #expect(throws: KernelError.self) { _ = try Engine.open(path) }
    }

    @Test func gapInJournalIsDetected() async throws {
        let path = try scratchDirectory("gap") + "/p.sqlite"
        let engine = try Engine.open(path)
        try await Workload.run(engine, count: 10, seed: 4)
        await engine.close()
        try rawExec(path, "DELETE FROM journal WHERE seq = 5", durable: false)
        #expect(throws: KernelError.self) { _ = try Engine.open(path) }
    }

    @Test func unknownFormatIsRejected() async throws {
        let path = try scratchDirectory("format") + "/p.sqlite"
        try await Engine.open(path).close()
        try rawExec(path, "UPDATE meta SET value = '99' WHERE key = 'schema'", durable: false)
        #expect(throws: KernelError.self) { _ = try Engine.open(path) }
    }

    /// #130 时建的、不含素材片段的工程（diff_format 是 clip-v1）：打开时在一个事务里逐级升到当前格式
    /// （clip-v6），文档原样；只读重建不改库；比本版本新的格式报清楚、不动库。clip-v1 还没有素材登记，
    /// 放了素材片段的 clip-v1 工程现在打不开，见下一条。
    @Test func clipV1ProjectIsUpgradedInPlace() async throws {
        let path = try scratchDirectory("upgrade") + "/p.sqlite"
        let old = try Engine.open(path)
        let expected = await old.document()
        await old.close()
        try rawExec(path, "UPDATE meta SET value = 'clip-v1' WHERE key = 'diff_format'", durable: false)

        let (rebuilt, _) = try Engine.rebuild(path, mode: .command, useSnapshot: false)
        #expect(rebuilt == expected)
        #expect(try rawInt(path, "SELECT count(*) FROM meta WHERE value = 'clip-v1'") == 1)
        let engine = try Engine.open(path)
        #expect(await engine.document() == expected)
        #expect(try rawInt(path, "SELECT count(*) FROM meta WHERE key = 'diff_format' AND value = 'clip-v6'") == 1)
        _ = try await engine.perform(importAsset("y"), actor: "user")
        await engine.close()

        try rawExec(path, "UPDATE meta SET value = 'clip-v9' WHERE key = 'diff_format'", durable: false)
        do {
            _ = try Engine.open(path)
            Issue.record("clip-v9 应当打不开")
        } catch let KernelError.corrupt(message) {
            #expect(message.contains("clip-v9") && message.contains("clip-v1"))
        }
        #expect(try rawInt(path, "SELECT count(*) FROM meta WHERE value = 'clip-v9'") == 1)
    }

    /// 开发期（还不要求先登记素材时）建的工程，片段引用没登记的素材：现在必须登记，这种工程打不开。
    /// 打开和只读重建都报清楚是开发期的旧工程、哪个素材没登记；库一个字节不改（clip-v1 的不升级）、不写日志。
    @Test(arguments: ["clip-v1", "clip-v5", "clip-v6"])
    func devEraProjectIsReportedAndLeftAlone(format: String) async throws {
        let path = try scratchDirectory("dev-era") + "/p.sqlite"
        try await writeDevEraProject(path, diffFormat: format)
        let (bytes, modified) = try fileState(path)
        let attempts: [() throws -> Void] = [
            { _ = try Engine.open(path) },
            { _ = try Engine.rebuild(path, useSnapshot: false) },
        ]
        for attempt in attempts {
            do {
                try attempt()
                Issue.record("开发期的旧工程应当打不开")
            } catch let KernelError.corrupt(message) {
                #expect(message.contains("开发期") && message.contains("素材 x") && message.contains("没登记"), "\(message)")
            }
        }
        let after = try fileState(path)
        #expect(after.0 == bytes && after.1 == modified, "库文件被改了")
        #expect(try rawInt(path, "SELECT count(*) FROM meta WHERE key = 'diff_format' AND value = '\(format)'") == 1)
        #expect(try rawInt(path, "SELECT count(*) FROM journal") == 1)
    }

    @Test func journalUsesWALAndRecordsFormat() async throws {
        let path = try scratchDirectory("pragma") + "/p.sqlite"
        let engine = try Engine.open(path)
        _ = try await engine.perform(importAsset(), actor: "u")
        #expect(FileManager.default.fileExists(atPath: path + "-wal"))
        #expect(try rawInt(path, "SELECT count(*) FROM meta WHERE key = 'diff_format' AND value = 'clip-v6'") == 1)
        await engine.close()
    }
}
