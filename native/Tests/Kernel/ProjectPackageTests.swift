// 工程包的内核两头（ProjectPackage.swift）：导出一个自洽的文件；从它新建作品。
import Foundation
@testable import Kernel
import Testing

/// 素材 a1、撤销底线、片段 c1（带请求键），Agent 的一份草稿没采用（先做了一步又撤回，再做一步）；日志 3 条。
private func source(_ name: String) async throws -> Engine {
    let engine = try Engine.open(try scratchDirectory(name) + "/p.sqlite")
    _ = try await engine.perform(importAsset("a1"), actor: "user")
    _ = try await engine.setUndoFloor(reason: "原来的底线", actor: "user")
    _ = try await engine.perform(InsertClip(track: "v1", clip: clip("c1", start: 0, length: 4 * second)), actor: "user",
                                 requestKey: "k1")
    // 撤回的那步文字长，占溢出页：撤回后那几页进空闲表，SQLite 默认的快速安全删除不抹它们
    let long = AddText(track: "t1", id: "t", start: 0, end: second,
                       title: Title(text: String(repeating: draftMarks[0] + " ", count: 400), size: 64))
    _ = try await engine.performInDraft(name: AddText.name, params: CanonicalJSON.encode(long), actor: "agent:x")
    _ = try await engine.undoInDraft(actor: "agent:x")
    let draft = InsertClip(track: "v1", clip: clip(draftMarks[1], start: 4 * second, length: second))
    _ = try await engine.performInDraft(name: InsertClip.name, params: CanonicalJSON.encode(draft), actor: "agent:x")
    return engine
}

/// 草稿里的记号：第一个在做了又撤回的那步里，第二个留在草稿里。导出文件里一个字节都不该有。
private let draftMarks = ["retracted-draft-zqx7", "live-draft-zqx8"]

private let exported = Task {
    let engine = try await source("pkg-fixture")
    let file = try scratchDirectory("pkg-fixture-out") + "/p.sqlite"
    _ = try await engine.exportProject(to: file)
    await engine.close()
    return file
}

private func count(_ path: String, _ table: String) throws -> Int64 { try rawInt(path, "SELECT count(*) FROM \(table)") }

private final class Seqs: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Int64] = []
    func add(_ seq: Int64) { lock.withLock { items.append(seq) } }
    var all: [Int64] { lock.withLock { items } }
}

@Suite struct ProjectPackageTests {
    /// 导出：一个回滚日志模式的文件，没有 -wal；整本日志带底线那条；草稿、请求键清空；素材登记带出来；目标已在
    /// 就拒。新建：作品在列表里，文档和原来一样，日志多一条底线、撤不回；原文件不变，暂存不留。
    @Test func exportThenCreate() async throws {
        let engine = try await source("pkg-round")
        let file = try scratchDirectory("pkg-round-out") + "/作品.sqlite"
        let export = try await engine.exportProject(to: file)
        let doc = await engine.document()
        #expect(export.lastSeq == 3 && export.assets.map(\.id) == ["a1"] && export.format == "clip-v6")
        #expect(try Data(contentsOf: URL(fileURLWithPath: file))[18] == 1)  // 页头写的是回滚日志，不是 WAL
        for tail in ["-wal", "-shm", ".partial", "-snapshots"] { #expect(!FileManager.default.fileExists(atPath: file + tail)) }
        #expect(try rawInt(file, "SELECT count(*) FROM journal WHERE name = 'set_undo_floor'") == 1)
        #expect(try count(file, "draft") == 0 && count(file, "draft_step") == 0 && count(file, "request") == 0)
        let bytes = try Data(contentsOf: URL(fileURLWithPath: file))
        #expect(draftMarks.allSatisfy { bytes.range(of: Data($0.utf8)) == nil })
        await #expect(throws: KernelError.self) { _ = try await engine.exportProject(to: file) }
        await engine.close()

        let library = try Library.open(try scratchDirectory("pkg-round-lib"))
        let before = try fileState(file)
        let item = try await library.createProject(fromExport: file, name: "包里的", relink: [], probe: { (item: Library.Item) throws in
            #expect(try library.list().isEmpty && library.deleted().isEmpty)  // 导入中：列表、回收站、打开都看不到
            #expect(throws: KernelError.self) { _ = try library.open(item.id) }
        })
        #expect(try library.list().map(\.id) == [item.id])
        #expect(try fileState(file) == before)
        let opened = try library.open(item.id)
        #expect(await opened.document() == doc)
        #expect(await opened.lastSeq == 4)
        #expect(await opened.atUndoFloor)
        #expect(!(await opened.canUndo))
        #expect(try await opened.undoFloorReason() == "从包新建「包里的」")
        #expect(await opened.liveDrafts().isEmpty)
        await opened.close()
        #expect(try FileManager.default.contentsOfDirectory(atPath: library.directory + "/package-import").isEmpty)
    }

    /// 导出在只读连接的读事务里做：导出半路上前台照常提交、落盘；导出文件停在开始那一刻。
    @Test func exportDoesNotHoldTheForeground() async throws {
        let engine = try await source("pkg-busy")
        let file = try scratchDirectory("pkg-busy-out") + "/p.sqlite"
        let start = await engine.lastSeq
        let during = Seqs()
        let export = try await engine.exportProject(to: file, probe: {
            let done = DispatchSemaphore(value: 0)
            Task {
                for (k, id) in ["c2", "c3"].enumerated() {
                    let insert = InsertClip(track: "v1", clip: clip(id, start: Ticks(10 + k) * second, length: second))
                    if let r = try? await engine.perform(insert, actor: "user") { during.add(r.seq) }
                }
                done.signal()
            }
            done.wait()  // 导出停在读事务里，等前台提交完两条
        })
        #expect(during.all == [start + 1, start + 2])
        #expect(export.lastSeq == start)
        #expect(try Engine.rebuild(file, useSnapshot: false).1.lastSeq == start)
        await engine.close()
        #expect(try Engine.rebuild(engine.path, useSnapshot: false).1.lastSeq == start + 2)
    }

    @Test func exportCollisionWithLateDestinationReportsIO() async throws {
        let engine = try Engine.open(scratchDirectory("pkg-late-source") + "/p.sqlite")
        let dir = try scratchDirectory("pkg-late-target")
        let target = URL(fileURLWithPath: dir).appendingPathComponent("export.sqlite")
        let competitor = Data("late writer's bytes".utf8)
        let exists = String(cString: strerror(EEXIST))
        await #expect(throws: KernelError.io("改名成「\(target.path)」失败：\(exists)")) {
            _ = try await engine.exportProject(to: target.path, probe: {
                do { try competitor.write(to: target, options: .withoutOverwriting) }
                catch { Issue.record("建竞争目标失败：\(error)") }
            })
        }
        await engine.close()
        #expect(try Data(contentsOf: target) == competitor)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir) == [target.lastPathComponent])
    }

    @Test func exportCollisionWithUnseenPartialReportsInvalid() async throws {
        let engine = try Engine.open(scratchDirectory("pkg-partial-source") + "/p.sqlite")
        let dir = try scratchDirectory("pkg-partial-target")
        let target = dir + "/export.sqlite"
        let partial = target + ".partial"
        let missing = "never-created.sqlite"
        await #expect(throws: KernelError.invalid("「\(partial)」已经有了，不覆盖")) {
            _ = try await engine.exportProject(to: target, probe: {
                do {
                    // 断链查起来不存在，但排他 open 仍会撞上竞争方占住的目录项。
                    try FileManager.default.createSymbolicLink(atPath: partial, withDestinationPath: missing)
                    #expect(!FileManager.default.fileExists(atPath: partial))
                } catch { Issue.record("建竞争暂存名失败：\(error)") }
            })
        }
        await engine.close()
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: partial) == missing)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir) == ["export.sqlite.partial"])
    }

    /// 不收的文件：不是 SQLite、旁边有 -wal、格式比本版本新、页头或表结构写坏、日志被改过（按差异重放照样打得开，按命令
    /// 重放对不上）、要换的素材不在。都抛错、带文件名；作品库没多一行，暂存不留，projects/ 里没东西，原文件不动。
    @Test func badFilesAreRefusedAndLeaveNothing() async throws {
        let baseline = try await exported.value
        let dir = try scratchDirectory("pkg-bad")
        let good = dir + "/p.sqlite"
        try FileManager.default.copyItem(atPath: baseline, toPath: good)
        func copy(_ name: String, _ sql: String? = nil) throws -> String {
            let path = dir + "/" + name
            try FileManager.default.copyItem(atPath: good, toPath: path)
            if let sql { try rawExec(path, sql, durable: false) }
            return path
        }
        let text = dir + "/text.sqlite"
        try Data("不是库".utf8).write(to: URL(fileURLWithPath: text))
        let wal = try copy("wal.sqlite")
        try Data([1]).write(to: URL(fileURLWithPath: wal + "-wal"))
        func damage(_ name: String, at offset: UInt64, _ bytes: Data) throws -> String {
            let path = try copy(name)
            let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
            try handle.seek(toOffset: offset)
            try handle.write(contentsOf: bytes)
            try handle.close()
            return path
        }
        let freelist = try damage("freelist.sqlite", at: 36, Data([0, 0, 0, 3]))  // 空闲页数不对：照读，完整性核对不过
        let schema = try damage("schema.sqlite", at: 100, Data(repeating: 0x5a, count: 400))  // 表结构那页坏了，一读就报
        let cases: [(String, [RelinkAsset], Bool)] = [  // 文件、要换的素材、是不是 invalid（不然是 corrupt）
            (text, [], true), (wal, [], true), (freelist, [], false), (schema, [], false),
            (try copy("newer.sqlite", "UPDATE meta SET value = 'clip-v9' WHERE key = 'diff_format'"), [], true),
            (try copy("tampered.sqlite", "UPDATE journal SET params = json_set(params, '$.clip.start', 1) WHERE seq = 3"),
             [], false),
            (good, [relink("zz")], true),
        ]
        let library = try Library.open(dir + "/lib")
        for (file, relinks, invalid) in cases {
            let before = try fileState(file)
            do {
                _ = try await library.createProject(fromExport: file, name: "坏", relink: relinks)
                Issue.record("\(file) 应当被拒")
            } catch let error as KernelError {
                #expect("\(error)".contains((file as NSString).lastPathComponent), "\(error)")
                switch error {
                case .invalid: #expect(invalid, "\(error)")
                case .corrupt: #expect(!invalid, "\(error)")
                default: Issue.record("\(error)")
                }
            }
            #expect(try fileState(file) == before)
        }
        let db = library.directory + "/library.sqlite"
        #expect(try count(db, "projects") == 0 && count(db, "package_imports") == 0)
        for sub in ["/package-import", "/projects"] {
            #expect(try FileManager.default.contentsOfDirectory(atPath: library.directory + sub).isEmpty)
        }
    }

    /// clip-v4 及以前的工程，插入的差异里没有画布（采用建议里的一步、直接插的都是）：升上来、再插一刀以后导出，
    /// 照样能从包新建（按命令重放不因为现在的插入会顺带定画布而对不上）。
    @Test func olderProjectsExportAndCreate() async throws {
        let dir = try scratchDirectory("pkg-v4")
        let path = dir + "/p.sqlite"
        var engine = try Engine.open(path)
        _ = try await engine.perform(importAsset("a1"), actor: "user")
        let step = InsertClip(track: "v1", clip: clip("c1", start: 0, length: second))
        _ = try await engine.performInDraft(name: InsertClip.name, params: CanonicalJSON.encode(step), actor: "agent:x")
        let draft = try #require(await engine.openDraft(of: "agent:x"))
        _ = try await engine.propose(actor: "agent:x", title: "放一段")
        _ = try await engine.adoptDraft(draft, actor: "user")
        _ = try await engine.perform(InsertClip(track: "v1", clip: clip("c2", start: second, length: second)), actor: "user")
        await engine.close()
        try rawExec(path, """
            UPDATE journal SET diff = json_remove(diff, '$.cv', '$.g[0].cv');
            UPDATE meta SET value = 'clip-v4' WHERE key = 'diff_format';
            """, durable: false)
        engine = try Engine.open(path)
        #expect(await engine.document().canvas == nil)
        _ = try await engine.perform(InsertClip(track: "v1", clip: clip("c3", start: 2 * second, length: second)), actor: "user")
        _ = try await engine.exportProject(to: dir + "/out.sqlite")
        let doc = await engine.document()
        await engine.close()
        let library = try Library.open(dir + "/lib")
        let opened = try library.open(try await library.createProject(fromExport: dir + "/out.sqlite", name: "老工程").id)
        #expect(await opened.document() == doc)
        await opened.close()
    }

    /// 要换的素材按顺序换上，执行者是 import，在底线之前：撤不回。
    @Test func relinksComeBeforeTheFloor() async throws {
        let file = try await exported.value
        let library = try Library.open(try scratchDirectory("pkg-relink-lib"))
        let item = try await library.createProject(fromExport: file, name: "换了素材", relink: [relink("a1")])
        let engine = try library.open(item.id)
        #expect(await engine.document().assets["a1"]?.path == "/新/a1.mov")
        let tail = try await engine.entries(after: 3, limit: 5)
        #expect(tail.map(\.name) == ["relink_asset", "set_undo_floor"] && tail.allSatisfy { $0.actor == "import" })
        #expect(!(await engine.canUndo))
        await engine.close()
    }

    /// 导入中的行，列表、打开都看不到。崩在改名之后（projects/ 里有、底线已设）：下次打开作品库算导完，打开就停在
    /// 底线上；库在却读不出来的也算导完，不挡作品库打开。崩在改名之前，重开时清理登记和暂存。
    @Test func crashedImportsAreSettledOnOpen() async throws {
        let file = try await exported.value
        let root = try scratchDirectory("pkg-crash-lib")
        var library = try Library.open(root)
        let item = try await library.createProject(fromExport: file, name: "改名后崩")
        try library.db.exec("""
            INSERT INTO package_imports VALUES ('\(item.id)', 0);
            INSERT INTO projects(id, name, created_at, opened_at) VALUES ('half', '改名前崩', 0, 0);
            INSERT INTO package_imports VALUES ('half', 0);
            INSERT INTO projects(id, name, created_at, opened_at) VALUES ('bad', '库坏了', 0, 0);
            INSERT INTO package_imports VALUES ('bad', 0);
            """)
        try FileManager.default.createDirectory(atPath: library.projectDirectory("bad"), withIntermediateDirectories: true)
        try Data("不是库".utf8).write(to: URL(fileURLWithPath: library.projectPath("bad")))
        let stage = root + "/package-import/half"
        try FileManager.default.createDirectory(atPath: stage, withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: file, toPath: stage + "/project.sqlite")
        #expect(try library.list().isEmpty && library.deleted().isEmpty)
        #expect(throws: KernelError.self) { _ = try library.open(item.id) }
        library.close()

        library = try Library.open(root)
        #expect(try library.list().map(\.name) == ["改名后崩", "库坏了"] && library.deleted().isEmpty)
        #expect(try count(root + "/library.sqlite", "package_imports") == 0)
        #expect(!FileManager.default.fileExists(atPath: stage))
        let opened = try library.open(item.id)
        #expect(await opened.atUndoFloor)
        #expect(try await opened.undoFloorReason() == "从包新建「改名后崩」")
        await opened.close()
        _ = try await library.createProject(fromExport: file, name: "下一次")
        #expect(try FileManager.default.contentsOfDirectory(atPath: root + "/package-import").isEmpty)
        library.close()
    }
}
