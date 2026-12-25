// 旧作品导入（K-14b）：整个导入跑一遍。旧目录照产品默认的布局放在作品库目录的 data/ 里，导完逐字节不变、
// 没多文件；拷进旧版的素材只克隆，克隆不了原地登记；原片不在登记占位；导完设撤销底线；续跑时没人动过的标记
// 删除重导，有人改过的留着、另导一份，设了底线的当成导完；没有导入表的老作品库照常打开。探测用假的，不碰媒体框架。
import Foundation
@testable import Kernel
import Testing

/// 假探测：宽高和旧版记的不一样（1920×1080，旧版记 1280×720），看导入用的是不是探测出来的。
private let probe: LegacyImport.Probe = { _ in
    MediaInfo(duration: 20 * second, width: 1920, height: 1080, frameDuration: second / 30, variableFrameRate: false,
              codec: "avc1", bitDepth: 8, transfer: "BT.709", primaries: "BT.709", matrix: "BT.709", rotation: 0,
              hasAudio: true)
}

/// 作品库目录，旧目录在它的 data/ 里（产品默认的布局）。
private func layout(_ name: String) throws -> (library: Library, old: String) {
    let root = try scratchDirectory(name)
    let old = try LegacyFixture.crashed(name, at: root + "/data")
    return (try Library.open(root), old)
}

private func projects(_ outcomes: [LegacyImportOutcome]) -> [String] {
    outcomes.compactMap { if case .imported(let p) = $0.result { p } else { nil } }
}

@Suite struct LegacyImporterTests {
    /// 两个作品都导成新作品：素材克隆进「导入的素材/」、属性用探测的；音乐原片不在，登记占位、记一行；命令都是
    /// import 写的，最后一步设撤销底线，导完撤不动；导入表记下最后一步的序号和损失清单。再跑一遍都跳过。旧目录
    /// 逐字节不变、没多文件。
    @Test func wholeImportLeavesTheOldDirectoryUntouched() async throws {
        let (library, old) = try layout("legacy-import")
        let before = try LegacyFixture.contents(old)
        let outcomes = try await LegacyImport.run(from: old, into: library, probe: probe)
        #expect(outcomes.map(\.work.name) == ["主片", "旁白"] && projects(outcomes).count == 2)
        #expect(try library.list().map(\.name).sorted() == ["口播 · 主片", "口播 · 旁白"])
        for project in projects(outcomes) {
            let engine = try library.open(project)
            let doc = await engine.document()
            let entries = try await engine.entries(after: 0, limit: 100)
            let (floor, canUndo) = (await engine.undoFloor, await engine.canUndo)
            await engine.close()
            let video = try #require(doc.assets[LegacyFixture.video])
            #expect(video.path == library.projectDirectory(project) + "/导入的素材/pause-composite.mp4")
            #expect(video.media.width == 1920 && FileManager.default.contents(atPath: video.path) == Data("画面".utf8))
            let music = try #require(doc.assets[LegacyFixture.music])
            #expect(AssetCheck.status(music) == .missing(explanation: LegacyImport.missingReason))
            #expect(doc.clipCount == 5 && entries.count == 9 && entries.allSatisfy { $0.actor == LegacyImport.actor })
            #expect(entries.last?.name == "set_undo_floor" && floor == entries.last?.seq && !canUndo)
            let record = try #require(try library.legacyImports().first { $0.project == project })
            #expect(record.done && record.lastSeq == entries.last?.seq)
            #expect(record.losses.contains("[原片找不到，片段保留，待重新关联] 素材「music-220hz.wav」：旧版记的位置上都没有这个文件；找到以后重新关联"))
        }
        let again = try await LegacyImport.run(from: old, into: library, probe: probe)
        #expect(again.map(\.result) == outcomes.map { .alreadyImported(project: projects([$0])[0]) })
        #expect(try library.list().count == 2)
        #expect(try LegacyFixture.contents(old) == before)
        #expect(try FileManager.default.contentsOfDirectory(atPath: library.directory + "/legacy-import").isEmpty)
    }

    /// 克隆不了（不在同一个盘）：原地登记旧目录里那份，不整份复制，损失清单每个素材一行、带名字和路径；旧目录照样不动。
    @Test func blobsAreOnlyClonedNeverCopied() async throws {
        let (library, old) = try layout("legacy-noclone")
        let blobs = old + "/product/product/blobs/"
        try FileManager.default.createDirectory(atPath: blobs + "b2", withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: blobs + "b2/" + LegacyFixture.musicHash, contents: Data("声音".utf8))
        let before = try LegacyFixture.contents(old)
        let outcomes = try await LegacyImport.run(from: old, into: library, probe: probe) { _, _ in
            throw KernelError.io("跨盘克隆不了")
        }
        let project = try #require(projects(outcomes).first)
        let engine = try library.open(project)
        let doc = await engine.document()
        await engine.close()
        #expect(doc.assets[LegacyFixture.video]?.path == blobs + "a1/" + LegacyFixture.videoHash)
        #expect(doc.assets[LegacyFixture.music]?.path == blobs + "b2/" + LegacyFixture.musicHash)
        #expect(try FileManager.default.contentsOfDirectory(atPath: library.projectDirectory(project) + "/导入的素材").isEmpty)
        let kept = outcomes[0].losses.filter { $0.contains("还放在旧版数据目录里") }
        #expect(kept == [("pause-composite.mp4", "a1/" + LegacyFixture.videoHash), ("music-220hz.wav", "b2/" + LegacyFixture.musicHash)]
            .map { "[近似] 素材「\($0)」（还放在旧版数据目录里：\(blobs + $1)）：没法克隆进新作品（不在同一个盘），先按原位置用着；"
                + "删旧版数据之前，先把它另存出来，再重新关联" })
        #expect(try LegacyFixture.contents(old) == before)
        // 撞名加后缀
        let folder = try scratchDirectory("legacy-names")
        FileManager.default.createFile(atPath: folder + "/a.mp4", contents: Data())
        #expect(LegacyImport.unused(folder, "a.mp4") == folder + "/a-2.mp4" && LegacyImport.unused(folder, "b") == folder + "/b")
    }

    /// 续跑：上次没导完（停在设底线之前）、没人动过的（日志头等于记下的序号，或只多一条导入写的）标记删除后重导；
    /// 有人改过的留着，另导一份放在旁边。
    @Test func resumeKeepsProjectsSomeoneEdited() async throws {
        let (library, old) = try layout("legacy-resume")
        let first = projects(try await LegacyImport.run(from: old, into: library, probe: probe))
        // 装作停在设底线之前：去掉底线那一条和 meta 里的值（设了底线以后崩的见下一条）
        for project in first {
            try rawExec(library.projectPath(project),
                        "DELETE FROM journal WHERE name = 'set_undo_floor'; DELETE FROM meta WHERE key = 'undo_floor'")
        }
        let edited = try library.open(first[1])
        _ = try await edited.perform(SetCanvas(width: 640, height: 360), actor: "user")
        await edited.close()
        // 装作两个都停在半路：主片停在执行完最后一步、还没记下序号的那一刻
        try library.db.exec("UPDATE legacy_imports SET done = 0, losses = '[]', last_seq = last_seq - 1")
        try library.db.exec("UPDATE legacy_imports SET last_seq = last_seq - 1 WHERE project = '\(first[0])'")
        let outcomes = try await LegacyImport.run(from: old, into: library, probe: probe)
        let second = projects(outcomes)
        #expect(second.count == 2 && Set(second).isDisjoint(with: first))
        #expect(try library.deleted().map(\.id) == [first[0]])
        #expect(try library.list().map(\.id).contains(first[1]))
        #expect(outcomes[0].note == nil && outcomes[1].note?.contains("有人改过") == true)
        #expect(try library.legacyImports().map(\.project).sorted() == second.sorted())
        // 日志头比记下的序号新两步以上，不看是谁写的，都算改过
        let fresh = try #require(try library.legacyImport(outcomes[0].work.id))
        let behind = LegacyImportRecord(work: fresh.work, revision: fresh.revision, project: fresh.project, done: false,
                                        lastSeq: fresh.lastSeq - 2, losses: [])
        let (same, newer) = (try await LegacyImport.untouched(fresh, library), try await LegacyImport.untouched(behind, library))
        #expect(same && !newer)
    }

    /// 设了撤销底线、还没标成导完就崩了：续跑认底线，当成导完，照记下的损失清单标上；不删、不重导，之后有人改过
    /// 也一样。
    @Test func resumeAfterTheFloorKeepsTheProject() async throws {
        let (library, old) = try layout("legacy-floor")
        let outcomes = try await LegacyImport.run(from: old, into: library, probe: probe)
        let first = projects(outcomes)
        let edited = try library.open(first[1])
        _ = try await edited.perform(SetCanvas(width: 640, height: 360), actor: "user")
        await edited.close()
        try library.db.exec("UPDATE legacy_imports SET done = 0, last_seq = last_seq - 1")
        let again = try await LegacyImport.run(from: old, into: library, probe: probe)
        #expect(again.map(\.result) == first.map { .alreadyImported(project: $0) })
        #expect(again.map(\.losses) == outcomes.map(\.losses) && again.allSatisfy { !$0.losses.isEmpty })
        #expect(try library.list().map(\.id).sorted() == first.sorted() && library.deleted().isEmpty)
        #expect(try library.legacyImports().allSatisfy(\.done))
    }

    /// 进度：先报复制，每个作品开始、导完各一次，导完带结果。两个作品之间取消就停：续跑时导完的跳过，没开始的照常
    /// 导。探测因为取消报错时，那个作品停下、留着没导完，不记成属性近似；下次删掉重导。
    @Test func progressAndCancelBetweenWorks() async throws {
        let (library, old) = try layout("legacy-progress")
        let seen = Seen()
        let task = Task {
            try await LegacyImport.run(from: old, into: library, probe: probe, progress: { p in
                seen.add(p)
                if case .finished = p.stage { withUnsafeCurrentTask { $0?.cancel() } }
            })
        }
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        let p = seen.all
        #expect(p.map { "\($0.index)/\($0.total)" } == ["0/0", "1/2", "1/2"] && p[0] == .init(stage: .copying, index: 0, total: 0, work: nil))
        guard case .finished(let done) = p[2].stage, case .importing = p[1].stage else { Issue.record("\(p)"); return }
        #expect(done.work == p[1].work && p[2].work == p[1].work && projects([done]).count == 1)
        #expect(try library.legacyImports().map(\.done) == [true] && library.list().count == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: library.directory + "/legacy-import").isEmpty)
        // 续跑：导完的跳过，没开始的照常导，什么都不删
        let rest = try await LegacyImport.run(from: old, into: library, probe: probe)
        #expect(rest.first?.result == .alreadyImported(project: projects([done])[0]) && projects(rest).count == 1)
        #expect(try library.deleted().isEmpty && library.legacyImports().allSatisfy(\.done))

        let (other, source) = try layout("legacy-probe-cancel")
        await #expect(throws: CancellationError.self) {
            _ = try await LegacyImport.run(from: source, into: other, probe: { _ in throw CancellationError() })
        }
        let half = try #require(try other.legacyImports().first)
        #expect(!half.done)
        let again = try await LegacyImport.run(from: source, into: other, probe: probe)
        #expect(again[0].work.id == half.work && again.allSatisfy { $0.losses.allSatisfy { !$0.contains("属性") } })
        #expect(try other.deleted().map(\.id) == [half.project] && projects(again).count == 2)
    }

    /// 没有导入表的老作品库照常打开，打开后补上这张表；作品表不动。
    @Test func oldLibraryGainsTheImportTable() throws {
        let root = try scratchDirectory("legacy-oldlib")
        try rawExec(root + "/library.sqlite", """
            CREATE TABLE projects(id TEXT PRIMARY KEY, name TEXT NOT NULL, created_at INTEGER NOT NULL,
              opened_at INTEGER NOT NULL, cover TEXT, deleted_at INTEGER) WITHOUT ROWID;
            INSERT INTO projects VALUES ('p1', '老作品', 1, 2, NULL, NULL);
            """, durable: false)
        let library = try Library.open(root)
        #expect(try library.list().map(\.name) == ["老作品"] && library.legacyImports().isEmpty)
        library.close()
        #expect(try rawInt(root + "/library.sqlite",
                           "SELECT count(*) FROM sqlite_master WHERE name = 'legacy_imports'") == 1)
    }
}

/// 收进度，回调在别的执行上下文里也能调。
private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [LegacyImportProgress] = []
    func add(_ p: LegacyImportProgress) { lock.withLock { items.append(p) } }
    var all: [LegacyImportProgress] { lock.withLock { items } }
}
