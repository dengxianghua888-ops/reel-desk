// 格式升级前的留底：把要升的库连同 -wal、-shm 和快照目录各留一份，放在库所在目录的
// backups/<旧格式名>-<北京时间>/ 下（比如 backups/clip-v2-20261210-093015/）。
//
// - 先用 APFS 克隆（clonefile：不多占空间，瞬间完成）；克隆失败（比如盘不是 APFS）退回普通复制；
//   复制也失败就报错，调用方不升级、库不动。
// - 留底时库开着但没有写入（升级在留底之后），库文件和 -wal 是一致的一套。
// - 留底不自动删：删和用户数据相关的东西要骅仔定。只有这一次留到一半失败时，清掉这次调用自己 mkdir
//   成功的那个目录（这次失败的半成品）；同一秒再升、目录名撞了就加 -2、-3，绝不覆盖已有的留底。
// - 工程库升级时由 `Store.open` 调；作品库（library.sqlite）以后加升级步骤时同样先调它。工程库以外的文件
//   （比如 Agent 线的 assistants.json）升级前调公开入口 `saveBeforeUpgrade`，同一套，别另写复制（第 8 条）。
// - 克隆、复制两步只给测试换掉（`StoreOptions.backup`，internal，测试用 @testable 看得到）。
import Foundation

public struct FormatBackup: Sendable {
    /// 克隆一个文件或目录（目标不存在）。
    var clone: @Sendable (_ from: String, _ to: String) throws -> Void
    /// 普通复制，克隆失败时用。
    var copy: @Sendable (_ from: String, _ to: String) throws -> Void
    /// 现在几点（留底目录名里的时间）。
    var now: @Sendable () -> Date = { Date() }

    static let standard = FormatBackup(
        clone: { from, to in
            guard clonefile(from, to, 0) == 0 else {
                throw KernelError.io("克隆 \(from) 失败：\(String(cString: strerror(errno)))")
            }
        },
        copy: { from, to in try FileManager.default.copyItem(atPath: from, toPath: to) })

    /// 给工程库以外的文件升级格式前留底（比如 assistants.json 从第 1 版升到第 2 版）：用 `standard` 那套，
    /// 留在文件所在目录的 backups/<旧格式名>-<北京时间>/ 下，返回留底目录。普通文件就只留它本身（旁边有
    /// -wal、-shm、-snapshots 的才一起留）。文件不在、或留底没成都抛 `KernelError.io`，半份清掉；调用方这时
    /// 不升级。
    @discardableResult
    public static func saveBeforeUpgrade(_ path: String, oldFormat: String) throws -> String {
        guard FileManager.default.fileExists(atPath: path) else { throw KernelError.io("要留底的 \(path) 不在") }
        return try standard.save(path, oldFormat: oldFormat)
    }

    /// 留底目录放在库所在目录下的这个子目录里。
    static func directory(for dbPath: String) -> String {
        (dbPath as NSString).deletingLastPathComponent + "/backups"
    }

    /// 把 `dbPath` 和它的 -wal、-shm、快照目录（在的才留）留一份，返回留底目录。失败抛 `KernelError.io`，
    /// 半份留底清掉。
    @discardableResult
    func save(_ dbPath: String, oldFormat: String) throws -> String {
        let fm = FileManager.default
        let items = [dbPath, dbPath + "-wal", dbPath + "-shm", SnapshotFile.directory(for: dbPath)]
            .filter { fm.fileExists(atPath: $0) }
        let parent = Self.directory(for: dbPath)
        let name = oldFormat + "-" + Self.stamp(now())
        var target = ""  // 只在这次 mkdir 成功后才有值
        do {
            try fm.createDirectory(atPath: parent, withIntermediateDirectories: true)
            target = try Self.newDirectory(in: parent, name: name)
            for item in items { try place(item, at: target + "/" + (item as NSString).lastPathComponent) }
            return target
        } catch {
            // 只清这次自己建的半份：路径来自上面的变量，再核对一遍在 backups/ 下、名字带这次的时间戳。
            if !target.isEmpty, (target as NSString).deletingLastPathComponent == parent,
               (target as NSString).lastPathComponent.hasPrefix(name) {
                try? fm.removeItem(atPath: target)
            }
            throw KernelError.io("升级前留底没成，没升级，原文件没动：\(error)")
        }
    }

    /// 把文件或目录 `item` 放一份到 `to`（目标不存在）：先克隆，不行再普通复制。旧作品导入复制旧库也用这个。
    func place(_ item: String, at to: String) throws {
        do {
            try clone(item, to)
        } catch {
            try? FileManager.default.removeItem(atPath: to)  // 克隆留下的残片，在调用方这次建的目录里
            try copy(item, to)
        }
    }

    /// 北京时间，精确到秒，文件名里不带冒号。
    static func stamp(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f.string(from: date)
    }

    /// 新建 `parent/name`；同名已有（同一秒升了两次）就加 -2、-3。
    static func newDirectory(in parent: String, name: String) throws -> String {
        for k in 1...100 {
            let path = parent + "/" + (k == 1 ? name : "\(name)-\(k)")
            if mkdir(path, 0o755) == 0 { return path }
            guard errno == EEXIST else {
                throw KernelError.io("建不了 \(path)：\(String(cString: strerror(errno)))")
            }
        }
        throw KernelError.io("\(parent) 下同名的留底目录太多")
    }
}
