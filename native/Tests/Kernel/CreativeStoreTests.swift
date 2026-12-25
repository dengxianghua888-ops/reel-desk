// 创作库存储：强杀后全有或全无、并发导入只有一份、别的版本不碰。
// 停在哪一步用 sqlite3_trace_v2 按语句定，产品里没有测试钩子。
import Foundation
@testable import Kernel
import SQLite3
import Testing

@Suite struct CreativeStoreTests {
    static let childFlag = "--creative-store-child"

    /// 三条固定内容，本机 ID 带上是谁起的，好分清回执里回的是哪一次的。
    private static func entries(_ owner: String) -> [CreativeStore.Entry] {
        (0..<3).map { ("sha-\($0)", "method", "\(owner)-\($0)", Data("{\"条目\":\($0)}".utf8)) }
    }

    private static func ids(_ owner: String) -> [String] { entries(owner).map(\.localID) }

    // 切 WAL 前、切完以后；建表后还没插；插了一条；全插完还没提交；提交以后、回执之前。
    @Test(arguments: [("PRAGMA journal_mode", 1), ("PRAGMA synchronous", 1), ("INSERT", 1), ("INSERT", 2),
                      ("COMMIT", 1), ("after", 1)])
    func forceKillLeavesAllOrNothing(sql: String, nth: Int) throws {
        let dir = try scratchDirectory("creative-kill")
        let old = URL(fileURLWithPath: dir + "/methods.json")
        try Data("旧库".utf8).write(to: old)
        try CrashHarness.killAtCheckpoint([Self.childFlag, dir, sql, String(nth)])

        let store = CreativeStore(directory: dir), committed = sql == "after"
        #expect(try store.items().map(\.localID) == (committed ? Self.ids("child") : []))
        for retry in ["parent", "again"] {
            let added = try store.add(Self.entries(retry))
            #expect(added.map(\.localID) == Self.ids(committed ? "child" : "parent"))
            #expect(added.map(\.isNew) == Array(repeating: !committed && retry == "parent", count: 3))
        }
        let items = try store.items()
        #expect(items.map(\.envelope) == Self.entries("").map(\.envelope))
        #expect(items.map(\.enabled) == [false, false, false])
        #expect(try Data(contentsOf: old) == Data("旧库".utf8))
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: dir)).subtracting(Self.files) == ["methods.json"])
    }

    private static let files: Set = ["creative.sqlite", "creative.sqlite-wal", "creative.sqlite-shm"]

    static func addInChild(_ args: [String]) -> Int32 {
        guard args.count == 3, let nth = Int(args[2]) else { return 1 }
        do {
            let store = CreativeStore(directory: args[0])
            if args[1] == "after" {
                _ = try store.add(entries("child"))
                CrashHarness.holdForKill()
            }
            let db = try Connection(path: store.path)
            var seen = 0
            let tap = SQLTap(db) { sql in
                if sql.hasPrefix(args[1]) { seen += 1 }
                if seen == nth { CrashHarness.holdForKill() }
            }
            _ = try withExtendedLifetime(tap) { try CreativeStore.add(entries("child"), to: db) }
            return 2
        } catch {
            print(error)
            return 3
        }
    }

    /// 一处正在首建、插到一半，另一处导入同一个包：后来的排队等，回的是先来那处的本机 ID。
    @Test func aSecondWriterQueuesAndFindsTheSameItems() throws {
        let store = CreativeStore(directory: try scratchDirectory("creative-queue"))
        let first = try Connection(path: store.path)
        nonisolated(unsafe) let second = try Connection(path: store.path)
        nonisolated(unsafe) var late: Result<[(localID: String, isNew: Bool)], any Error>?
        let queued = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
        // 后来的一碰到写锁就报信，先来的这才往下走；没排队就结束了（出错）也报信，免得互相等。
        sqlite3_busy_handler(second.handle, { context, attempt in
            Unmanaged<DispatchSemaphore>.fromOpaque(context!).takeUnretainedValue().signal()
            usleep(50)
            return attempt < 100_000 ? 1 : 0
        }, Unmanaged.passUnretained(queued).toOpaque())
        var inserts = 0
        let tap = SQLTap(first) { sql in
            if sql.hasPrefix("INSERT") { inserts += 1 }
            guard inserts == 2, late == nil, sql.hasPrefix("INSERT") else { return }
            Thread.detachNewThread {
                late = Result { try CreativeStore.add(Self.entries("late"), to: second) }
                queued.signal()
                done.signal()
            }
            queued.wait()
        }
        let early = try withExtendedLifetime(tap) { try CreativeStore.add(Self.entries("early"), to: first) }
        done.wait()
        #expect(early.map(\.isNew) == [true, true, true])
        let found = try? late?.get()
        #expect(found?.map(\.localID) == Self.ids("early"), "\(String(describing: late))")
        #expect(found?.map(\.isNew) == [false, false, false])
        #expect(try store.items().map(\.localID) == Self.ids("early"))
    }

    /// 别处占着写锁、库还没切 WAL：SQLite 这时当场报忙，导入要自己等。
    @Test func theFirstImportWaitsWhileAnotherConnectionIsCreating() throws {
        let store = CreativeStore(directory: try scratchDirectory("creative-first"))
        let other = try Connection(path: store.path), db = try Connection(path: store.path)
        try other.exec("BEGIN IMMEDIATE")
        var attempts = 0
        let tap = SQLTap(db) { sql in
            if sql.hasPrefix("PRAGMA journal_mode") { attempts += 1 }
            if attempts == 2 { try? other.exec("COMMIT") }
        }
        let added = try? withExtendedLifetime(tap) { try CreativeStore.add(Self.entries("mine"), to: db) }
        #expect(added?.map(\.localID) == Self.ids("mine"))
        #expect(attempts >= 2)
    }

    @Test func simultaneousImportsKeepOneCopy() throws {
        let store = CreativeStore(directory: try scratchDirectory("creative-race"))
        let lock = NSLock()
        nonisolated(unsafe) var results: [[(localID: String, isNew: Bool)]] = []
        DispatchQueue.concurrentPerform(iterations: 4) { i in
            let added = try? store.add(Self.entries("w\(i)"))
            lock.withLock { results.append(added ?? []) }
        }
        let kept = try store.items().map(\.localID)
        #expect(kept.count == 3)
        #expect(results.allSatisfy { $0.map(\.localID) == kept })
        #expect(results.filter { $0.contains(where: \.isNew) }.count == 1)
    }

    @Test func readingNeverCreatesTheFileAndSwitchesPersist() throws {
        let dir = try scratchDirectory("creative-lazy"), store = CreativeStore(directory: dir)
        #expect(try store.items().isEmpty)
        #expect(try store.add([]).isEmpty)
        #expect(throws: KernelError.self) { try store.setEnabled("mine-1", true) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir).isEmpty)

        _ = try store.add(Self.entries("mine"))
        try store.setEnabled("mine-1", true)
        #expect(try store.items().map(\.enabled) == [false, true, false])
        #expect(try store.add(Self.entries("again")).map(\.localID) == Self.ids("mine"))
        try store.setEnabled("mine-1", false)
        #expect(throws: KernelError.invalid("没有这个创作条目：mine-9")) { try store.setEnabled("mine-9", true) }
        #expect(try !store.items().contains(where: \.enabled))
    }

    /// 一行的摘要列坏了，恰好是另一份内容的：不能当「已有」回它的本机 ID，整包回滚。
    @Test func aKnownDigestWithAnotherBodyRejectsThePackage() throws {
        let store = CreativeStore(directory: try scratchDirectory("creative-digest")), mine = Self.entries("mine")
        _ = try store.add([mine[0]])
        try rawExec(store.path, "UPDATE item SET sha256='sha-1'")
        let before = try store.items()
        #expect(throws: KernelError.corrupt("创作条目 mine-0 的摘要和正文对不上")) { try store.add([mine[2], mine[1]]) }
        #expect(try store.items() == before)
        #expect(try rawInt(store.path, "SELECT count(*) FROM item WHERE sha256='sha-1'") == 1)
    }

    // 带 DELETE 的那条没有 -wal、-shm：先切 WAL 再查版本的写法会改它的文件头，还多出两个文件。
    @Test(arguments: ["PRAGMA user_version=2", "PRAGMA user_version=2; PRAGMA journal_mode=DELETE",
                      "PRAGMA user_version=-1", "PRAGMA user_version=0", "垃圾"])
    func otherFormatsAreRejectedUntouched(change: String) throws {
        let dir = try scratchDirectory("creative-format"), store = CreativeStore(directory: dir)
        if change == "垃圾" {
            try Data(repeating: 0x41, count: 8192).write(to: URL(fileURLWithPath: store.path))
        } else {
            _ = try store.add(Self.entries("mine"))
            try rawExec(store.path, change)
        }
        let before = try fileState(store.path), names = try Set(FileManager.default.contentsOfDirectory(atPath: dir))
        #expect(throws: KernelError.self) { try store.items() }
        #expect(throws: KernelError.self) { try store.add(Self.entries("other")) }
        #expect(throws: KernelError.self) { try store.setEnabled("mine-0", true) }
        #expect(try fileState(store.path) == before)
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: dir)) == names)
    }
}

/// 产品连接上每条语句开始执行前，同步回调它的 SQL。
private final class SQLTap {
    private let body: (String) -> Void

    init(_ db: Connection, _ body: @escaping (String) -> Void) {
        self.body = body
        sqlite3_trace_v2(db.handle, UInt32(SQLITE_TRACE_STMT), { _, context, _, sql in
            guard let context, let sql else { return 0 }
            Unmanaged<SQLTap>.fromOpaque(context).takeUnretainedValue()
                .body(String(cString: sql.assumingMemoryBound(to: CChar.self)))
            return 0
        }, Unmanaged.passUnretained(self).toOpaque())
    }
}
