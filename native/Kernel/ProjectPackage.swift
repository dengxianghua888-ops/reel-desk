// 工程包的入库和本机 SQLite 备份。对外分享的编辑状态见 PortableProject.swift。
//
// 导出（`Engine.exportProject`）：
// - 在引擎队列上另开一条只读连接、开读事务、读一次日志头，同时记下文档里的素材登记：命令在这条队列上一个
//   接一个提交，所以这一刻的读快照、日志头和文档是同一个状态。之后队列就放开，前台照常提交、落盘（第 1 条）；
//   复制在后台线程上用 SQLite 在线备份把这个读快照整个写进 <目标>.partial。没用 VACUUM INTO：它不能在
//   事务里跑（SQLite 报 cannot VACUUM from within a transaction），自己开的快照和读到的日志头对不上号。
// - 副本改成回滚日志模式（单文件），清空比较轮、草稿和请求键：表留着，格式不变；再
//   VACUUM 重写一遍，源库里早先删掉、还留在空闲页和页内空隙里的内容（丢掉、撤回的草稿步）也不跟出去。没采用的
//   建议不跟包走；请求键只对本机那次会话有意义。整本日志（含撤销底线那条）和 meta 照带。不带 -wal、-shm、
//   快照目录（新地方打开时重放、重建）、素材本体。
// - 目标或 .partial 已在就拒，不覆盖；写完 fsync 再改名（RENAME_EXCL），半成品删掉。
//
// 从包新建（`Library.createProject(fromExport:)`）：
// - 作品表先登记一行，同时记进 package_imports，算「导入中」：列表、回收站、打开都看不到。顺带清掉
//   package-import/ 下不属于导入中作品的暂存（上次崩在半路留下的）。
// - 复制（先克隆）到 <库目录>/package-import/<id>/ 暂存，在副本上核对：SQLite 完整性；是工程库；格式认识
//   （比本版本新的拒，旧的打开时照常升级、先留底）；按命令重放和按差异重放一致。原文件只读；旁边有非空的
//   -wal 就拒。然后清空比较轮、草稿和请求键，打开，按 `relink` 执行 relink_asset，设撤销底线（「从包新建「名字」」），
//   执行者都是 import。可移植工程从空库执行 restore_project_state，重连后也用同一条命令设底线。
//   关上，用排他改名发布进 projects/<id>/，刷目录后才删 package_imports 那一行。
// - 失败：抛 invalid（不是导出的工程、格式太新、素材对不上）或 corrupt（文件坏了、重放对不上），消息带文件名；
//   删掉这次登记的行和这次的暂存目录，作品库和原文件都不变。
// - 崩在中途：下次 `Library.open` 看 package_imports 里剩下的行。projects/<id>/ 在、底线已设的算导完；
//   不然删登记和暂存。目录锁保留仍在运行的导入，未登记的暂存也在重开时清理。
import Foundation
import SQLite3

/// 本机 SQLite 备份的结果，日志仍带本机素材身份。工程包分享入口使用 `Engine.portableSnapshot`。
public struct ProjectExport: Sendable, Equatable {
    /// 导出的文件。
    public let path: String
    /// 文件里日志最后一条的序号：导出开始那一刻的。
    public let lastSeq: Int64
    /// 工程库格式（meta 里的 diff_format）。
    public let format: String
    /// 那一刻文档里的素材登记，按 id 排。
    public let assets: [Asset]
}

extension Engine {
    /// 创建本机 SQLite 备份（见文件头）。只在开头占一下引擎队列，复制期间前台照常剪。
    public func exportProject(to path: String) async throws -> ProjectExport {
        try await exportProject(to: path, probe: nil)
    }

    /// `probe` 只给测试用：快照定下、队列放开以后，复制之前调一次。
    func exportProject(to file: String, probe: (@Sendable () -> Void)?) async throws -> ProjectExport {
        try AtomicFileExport.refuseExisting(file)
        let reader = ProjectPackage.Reader(try Connection(path: path, readOnly: true))
        try reader.connection.exec("BEGIN")
        let seq = Int64(try reader.connection.scalar("SELECT ifnull(max(seq), 0) FROM journal") ?? "") ?? 0
        let assets = document().assets.values.sorted { $0.id < $1.id }
        let format = try await ProjectPackage.offQueue {
            probe?()
            return try ProjectPackage.write(reader.connection, to: file)
        }
        return ProjectExport(path: file, lastSeq: seq, format: format, assets: assets)
    }
}

extension Library {
    /// 从可移植编辑状态新建作品。发布前可在本次独占的暂存目录写附件，抛错则取消导入。
    public func createProject(fromSnapshot snapshot: PortableProjectSnapshot, name: String,
                              relink: [RelinkAsset] = [],
                              beforePublish: (@Sendable (String) throws -> Void)? = nil) async throws -> Item {
        try await createProject(fromSnapshot: snapshot, name: name, relink: relink, beforePublish: beforePublish, probe: nil)
    }

    /// 发布钩子只供测试：排他改名前、改名并刷目录后各调用一次。
    func createProject(fromSnapshot snapshot: PortableProjectSnapshot, name: String, relink: [RelinkAsset],
                       beforePublish: (@Sendable (String) throws -> Void)? = nil,
                       probe: (@Sendable (Item, Bool) throws -> Void)?) async throws -> Item {
        try await importProject(name: name, seed: RestoreProjectState(state: snapshot.state), relink: relink,
                                beforePublish: beforePublish, probe: probe)
    }

    /// 从导出的工程文件新建作品（见 ProjectPackage.swift 文件头）。`relink` 在设底线之前按顺序执行，
    /// 执行者是 import。返回时已导完，作品在列表里，打开就停在撤销底线上。
    public func createProject(fromExport file: String, name: String, relink: [RelinkAsset] = []) async throws -> Item {
        try await createProject(fromExport: file, name: name, relink: relink, probe: nil)
    }

    /// `probe` 只给测试用：底线设好、改名进 projects/ 之前调一次。
    func createProject(fromExport file: String, name: String, relink: [RelinkAsset],
                       probe: (@Sendable (Item) throws -> Void)?) async throws -> Item {
        do {
            return try await importProject(name: name, backup: file, relink: relink, probe: { item, renamed in
                if !renamed { try probe?(item) }
            })
        } catch {
            throw ProjectPackage.named(error, file)
        }
    }

    private func importProject(name: String, backup: String? = nil, seed: RestoreProjectState? = nil,
                               relink: [RelinkAsset], beforePublish: (@Sendable (String) throws -> Void)? = nil,
                               probe: (@Sendable (Item, Bool) throws -> Void)?) async throws -> Item {
        let (item, stage) = try beginPackageImport(name)
        // 持有暂存目录的锁直到发布或取消登记。改名后仍是同一个目录。
        defer { withExtendedLifetime(stage) {} }
        let actor = LegacyImport.actor
        do {
            let engine = try await ProjectPackage.offQueue {
                if let backup { try ProjectPackage.prepare(backup, stage: stage.path) }
                var options = StoreOptions()
                options.packageImportStage = seed != nil
                return try Engine.open(stage.path + "/project.sqlite", options: options)
            }
            do {
                if let seed { _ = try await engine.perform(seed, actor: actor) }
                for command in relink { _ = try await engine.perform(command, actor: actor) }
                _ = try await engine.setUndoFloor(reason: "从包新建「\(name)」", actor: actor)
                if seed != nil { try await engine.snapshotPackageStage() }
                await engine.close()
            } catch {
                await engine.close()
                throw error
            }
            try probe?(item, false)
            if let beforePublish {
                try await ProjectPackage.offQueue {
                    let marker = stage.path + ProjectPackage.attachmentMarker
                    try Data().write(to: URL(fileURLWithPath: marker))
                    try [marker, stage.path].forEach(AtomicFileExport.sync)
                    try beforePublish(stage.path)
                    try FileManager.default.removeItem(atPath: marker)
                    try AtomicFileExport.syncTree(stage.path)
                }
            } else {
                try AtomicFileExport.sync(stage.path)
            }
            try AtomicFileExport.renameExclusively(stage.path, to: projectDirectory(item.id))
        } catch {
            removePackageStage(stage.path)
            do { try locked { try transaction { try endPackageImport(item.id, done: false) } } }
            catch { NSLog("清理导入登记 %@ 失败：%@", item.id, String(describing: error)) }
            throw error
        }
        // 改名成功后，任何失败都保留登记，让恢复流程从已发布目录收尾。
        try syncImportDirectories()
        try probe?(item, true)
        try locked { try transaction { try endPackageImport(item.id, done: true) } }
        return item
    }

    private var packageStagingRoot: String { directory + "/" + ProjectPackage.staging }

    private func syncImportDirectories() throws {
        try AtomicFileExport.sync(directory + "/projects")
        // 旧版本留下的登记可能没有暂存根目录。
        if FileManager.default.fileExists(atPath: packageStagingRoot) { try AtomicFileExport.sync(packageStagingRoot) }
        try AtomicFileExport.sync(directory)
    }

    /// 在登记事务内清理残留、创建并锁定本次的唯一暂存目录，再写隐藏标记。
    private func beginPackageImport(_ name: String) throws -> (Item, ProjectPackage.StageLock) {
        let root = packageStagingRoot
        return try create(names: [name], register: { item in
            let fm = FileManager.default
            try fm.createDirectory(atPath: root, withIntermediateDirectories: true)
            try cleanUnregisteredPackageStages()
            let path = root + "/" + item.id
            try fm.createDirectory(atPath: path, withIntermediateDirectories: false)
            guard let stage = try ProjectPackage.StageLock.ifPresent(path), try stage.claim() else {
                throw KernelError.io("无法独占暂存目录")
            }
            try db.exec("INSERT INTO package_imports VALUES ('\(item.id)', \(item.createdAt))")
            return (item, stage)
        })[0]
    }

    /// 在作品库事务里结束登记。没导成时一并移除隐藏作品的索引行。
    private func endPackageImport(_ id: String, done: Bool) throws {
        if !done {
            let s = try db.prepare("DELETE FROM projects WHERE id = ?")
            defer { s.finalize() }
            try s.bind(1, id)
            _ = try s.step()
        }
        let s = try db.prepare("DELETE FROM package_imports WHERE project = ?")
        defer { s.finalize() }
        try s.bind(1, id)
        _ = try s.step()
    }

    private func importingIDs() throws -> [String] {
        let s = try db.prepare("SELECT project FROM package_imports")
        defer { s.finalize() }
        var out: [String] = []
        while try s.step() { out.append(s.text(0) ?? "") }
        return out
    }

    /// 打开作品库时收拾上次崩在半路的导入：projects/<id>/ 在、底线已设的算导完。改名在设好底线、
    /// 关上之后，库在却读不出来（坏了）也算导完：留在列表里，打开时照常报「作品打不开」，不藏，也不挡作品库打开。
    func recoverPackageImports() throws {
        try locked {
            try transaction {
                for id in try importingIDs() {
                    // 目录只会从暂存移到发布位置。先尝试暂存，遇到并发改名再打开发布位置。
                    let stagingPath = packageStagingRoot + "/" + id
                    let stage = try ProjectPackage.StageLock.ifPresent(stagingPath)
                        ?? ProjectPackage.StageLock.ifPresent(projectDirectory(id))
                    if let stage, try !stage.claim() { continue }
                    defer { withExtendedLifetime(stage) {} }
                    let done = recoveredImportIsPublished(id)
                    if done { try syncImportDirectories() }
                    try endPackageImport(id, done: done)
                }
                try cleanUnregisteredPackageStages()
            }
        }
    }

    private func removePackageStage(_ path: String) {
        do { try FileManager.default.removeItem(atPath: path) }
        catch { NSLog("清理导入暂存 %@ 失败，下次重开重试：%@", path, String(describing: error)) }
    }

    private func cleanUnregisteredPackageStages() throws {
        // 两处调用都持有写事务，活跃的导入仍有登记。
        let busy = Set(try importingIDs()), fm = FileManager.default, root = packageStagingRoot
        do {
            guard try fm.attributesOfItem(atPath: root)[.type] as? FileAttributeType == .typeDirectory else { return }
            for entry in try fm.contentsOfDirectory(atPath: root) where !busy.contains(entry) {
                removePackageStage(root + "/" + entry)
            }
        } catch CocoaError.fileNoSuchFile {} catch CocoaError.fileReadNoSuchFile {}
        catch { NSLog("扫描导入暂存 %@ 失败，下次重开重试：%@", root, String(describing: error)) }
    }

    private func recoveredImportIsPublished(_ id: String) -> Bool {
        let path = projectPath(id)
        guard FileManager.default.fileExists(atPath: path) else { return false }
        // 保留旧备份导入的契约：已发布但现在损坏的库仍列出，打开时报告。
        let floor = try? { () throws -> Int64 in
            let c = try Connection(path: path, readOnly: true)
            defer { c.close() }
            return Int64(try c.scalar("SELECT value FROM meta WHERE key = 'undo_floor'") ?? "") ?? 0
        }()
        return floor.map { $0 > 0 } ?? true
    }
}

enum ProjectPackage {
    static let attachmentMarker = "/.writing-package-attachments"
    /// 从包新建时的暂存目录，在作品库目录下。
    static let staging = "package-import"

    /// 锁跟着目录改名；进程退出时自动释放。恢复检查用非阻塞锁，库打开无需等正在运行的导入。
    final class StageLock: @unchecked Sendable {
        let path: String
        private let fd: Int32

        private init(_ path: String, fd: Int32) {
            self.path = path
            self.fd = fd
        }

        static func ifPresent(_ path: String) throws -> StageLock? {
            let fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            if fd >= 0 { return StageLock(path, fd: fd) }
            if errno == ENOENT { return nil }
            throw KernelError.io("打不开导入目录「\(path)」：\(errnoText)")
        }

        func claim() throws -> Bool {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 { return true }
            if errno == EWOULDBLOCK { return false }
            throw KernelError.io("锁定导入目录「\(path)」失败：\(errnoText)")
        }

        deinit { close(fd) }
    }

    /// 导出用的只读连接：在引擎队列上开读事务，交给后台线程复制（同一时间只有一个线程用它）。
    final class Reader: @unchecked Sendable {
        let connection: Connection
        init(_ connection: Connection) { self.connection = connection }
    }

    /// 会碰盘的活放到后台线程上跑，不占 Swift 并发的公共线程池。
    static func offQueue<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { c in
            DispatchQueue.global(qos: .userInitiated).async { c.resume(with: Result { try body() }) }
        }
    }

    /// 把 `reader` 读事务里的快照写成 `file`，返回格式名。
    static func write(_ reader: Connection, to file: String) throws -> String {
        try AtomicFileExport.writeAfterPreflight(to: file) { partial in
            let out = try Connection(path: partial)
            defer { out.close() }
            _ = try out.scalar("PRAGMA locking_mode=EXCLUSIVE")  // 暂存只用这一个连接，进入 WAL 时不创建 -shm。
            try reader.backup(into: out)
            reader.close()
            _ = try out.scalar("PRAGMA journal_mode=DELETE")  // 备份连页头一起抄来了 WAL 标记
            try clearSession(out)
            try out.exec("VACUUM")
            let format = try out.scalar("SELECT value FROM meta WHERE key = 'diff_format'") ?? ""
            out.close()
            return format
        }
    }

    /// 复制到暂存、核对、清空比较轮、草稿和请求键。任何一条不过都抛错。
    static func prepare(_ file: String, stage: String) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: file) else { throw KernelError.invalid("文件不在") }
        if let size = (try? fm.attributesOfItem(atPath: file + "-wal"))?[.size] as? Int, size > 0 {
            throw KernelError.invalid("旁边有没并回去的 -wal，不是导出的工程文件")
        }
        try fm.createDirectory(atPath: stage, withIntermediateDirectories: true)
        let copy = stage + "/project.sqlite"
        try FormatBackup.standard.place(file, at: copy)
        let c = try Connection(path: copy)
        defer { c.close() }
        let ok: String?
        do { ok = try c.scalar("PRAGMA integrity_check") } catch KernelError.sqlite(code: SQLITE_NOTADB, message: _) {
            throw KernelError.invalid("不是 SQLite 文件")
        }
        guard ok == "ok" else { throw KernelError.corrupt("文件坏了，SQLite 完整性核对没过") }
        guard try c.scalar("SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name IN ('journal', 'meta')")
                == "2" else { throw KernelError.invalid("不是工程文件（没有日志）") }
        do { try Store.checkFormat(c, allowUpgradable: true) } catch KernelError.corrupt(let m) {
            throw KernelError.invalid(m)
        }
        try clearSession(c)
        c.close()
        let (byDiff, _) = try Engine.rebuild(copy, mode: .diff, useSnapshot: false)
        let (byCommand, _) = try Engine.rebuild(copy, mode: .command, useSnapshot: false)
        guard byDiff == byCommand else { throw KernelError.corrupt("按命令重放和日志里的差异对不上，日志被改过") }
    }

    /// 一起清空会话表，避免新草稿复用旧轮的成员编号；旧格式没有的表跳过。
    private static func clearSession(_ c: Connection) throws {
        try c.exec("BEGIN IMMEDIATE")
        do {
            for table in ["review_round_member", "review_round", "draft_step", "draft", "request"]
            where try c.scalar("SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = '\(table)'") == "1" {
                try c.exec("DELETE FROM \(table)")
            }
            try c.exec("COMMIT")
        } catch {
            try? c.exec("ROLLBACK")
            throw error
        }
    }

    /// 消息前面带上文件名；SQLite 读到坏页算文件坏了。
    static func named(_ error: Error, _ file: String) -> Error {
        let name = "「\((file as NSString).lastPathComponent)」："
        switch error as? KernelError {
        case .invalid(let m)?: return KernelError.invalid(name + m)
        case .corrupt(let m)?: return KernelError.corrupt(name + m)
        case .sqlite(let code, let m)? where code & 0xff == SQLITE_CORRUPT: return KernelError.corrupt(name + m)
        default: return error
        }
    }
    private static var errnoText: String { String(cString: strerror(errno)) }
}
