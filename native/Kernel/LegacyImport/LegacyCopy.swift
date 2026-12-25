// 旧作品导入（K-14b）的第一步：把旧版数据目录里要读的几样复制到新版作品库目录下，后面只对这一份操作。
//
// - 复制哪些：三个库（product/workspace-product.sqlite、product/l2-assets.sqlite、c-command.sqlite）连同各自的
//   -wal、-shm，和单独存的文档目录 product/product/documents/。用 FormatBackup 那一套：先克隆，不行再普通复制。
//   拷进旧版的素材（blobs）不复制，导入时再按素材处理。
// - 原目录一律不写。里面的库连只读也不开（只读打开 WAL 库时 SQLite 会在旁边建 -shm），复制只读源文件。
// - 复制前后比对每个源文件在不在、大小和修改时间。有变，说明旧版还开着、正在写，这时就停。旧版在不在跑，由界面
//   先查（NSRunningApplication），这里只是兜底。
// - 复制出来的每个库都跑 PRAGMA integrity_check，不是 ok 就停。
// - 副本放在新版作品库目录的 legacy-import/copy-<北京时间>/ 下。导入跑完（成功失败都一样）调 `remove` 删掉，
//   续跑时重新复制。这里出错时，自己删掉复制了一半的那份。
// - 新旧两个目录要分开：作品库目录不能就是旧数据目录，也不能在它里面。产品默认的旧目录「剪辑Agent/data」在
//   作品库目录「剪辑Agent/」里面，这样没问题：新版只往作品库自己的文件和子目录里写。
import Foundation

public struct LegacyCopy: Sendable {
    /// 原来的旧版数据目录（有 product/workspace-product.sqlite 的那一层）。只读。
    public let original: String
    /// 复制出来的那份。
    public let directory: String

    static let databases = ["product/workspace-product.sqlite", "product/l2-assets.sqlite", "c-command.sqlite"]
    static let documents = "product/product/documents"

    /// `path` 是不是旧版的数据目录：里面有 product/workspace-product.sqlite。界面用它决定出不出「导入旧作品」，
    /// `make` 开头查的也是它。只看文件在不在，不打开。
    public static func isLegacyDirectory(_ path: String) -> Bool {
        var folder: ObjCBool = false
        let file = (path as NSString).standardizingPath + "/" + databases[0]
        return FileManager.default.fileExists(atPath: file, isDirectory: &folder) && !folder.boolValue
    }

    /// 把 `original` 复制到作品库目录 `library` 下并核对。旧版还在写、库有损坏、两个目录没分开时抛错，
    /// 什么都不留。
    public static func make(from original: String, library: String) throws -> LegacyCopy {
        try make(from: original, library: library, backup: .standard)
    }

    /// 克隆、复制两步可以给测试换掉。
    static func make(from original: String, library: String, backup: FormatBackup) throws -> LegacyCopy {
        let fm = FileManager.default
        let old = (original as NSString).standardizingPath
        guard isLegacyDirectory(old) else {
            throw KernelError.invalid("这里不是旧版的数据目录（没有 \(databases[0])）：\(original)")
        }
        let realOld = (old as NSString).resolvingSymlinksInPath
        let realLibrary = ((library as NSString).standardizingPath as NSString).resolvingSymlinksInPath
        guard realLibrary != realOld, !realLibrary.hasPrefix(realOld + "/") else {
            throw KernelError.invalid("新版作品库目录不能是旧版数据目录，也不能放在它里面：\(library)")
        }
        let items = databases.flatMap { [$0, $0 + "-wal", $0 + "-shm"] } + [documents]
        let before = items.map { state(old + "/" + $0) }
        let parent = realLibrary + "/legacy-import"
        try fm.createDirectory(atPath: parent, withIntermediateDirectories: true)
        let target = try FormatBackup.newDirectory(in: parent, name: "copy-" + FormatBackup.stamp(backup.now()))
        do {
            for (item, seen) in zip(items, before) where seen != nil {
                let to = target + "/" + item
                try fm.createDirectory(atPath: (to as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                try backup.place(old + "/" + item, at: to)
            }
            guard items.map({ state(old + "/" + $0) }) == before else {
                throw KernelError.invalid("复制时旧版的库在变，旧版可能还开着：先退出旧版，再导入")
            }
            for db in databases where fm.fileExists(atPath: target + "/" + db) { try check(target, db) }
            return LegacyCopy(original: old, directory: target)
        } catch {
            try? fm.removeItem(atPath: target)
            throw error
        }
    }

    /// 读这份副本。素材路径指回原目录。
    public func open() throws -> LegacyStore { try LegacyStore(directory: directory, originals: original) }

    /// 删掉副本。导入跑完以后调，成功失败都调。
    public func remove() { try? FileManager.default.removeItem(atPath: directory) }

    /// 文件在不在、多大、什么时候改的；不在时是 nil。
    private static func state(_ path: String) -> [Int64]? {
        var s = stat()
        guard lstat(path, &s) == 0 else { return nil }
        return [Int64(s.st_size), Int64(s.st_mtimespec.tv_sec), Int64(s.st_mtimespec.tv_nsec)]
    }

    /// 只读打开副本里的库跑完整性检查。打不开、或者结果不是 ok，都算坏了。
    private static func check(_ directory: String, _ name: String) throws {
        let result: String?
        do {
            let c = try Connection(path: directory + "/" + name, readOnly: true)
            defer { c.close() }
            result = try c.scalar("PRAGMA integrity_check")
        } catch {
            throw KernelError.corrupt("旧版的库 \(name) 读不了（\(error)），没有导入")
        }
        guard result == "ok" else {
            throw KernelError.corrupt("旧版的库 \(name) 有损坏（\(result ?? "没有结果")），没有导入")
        }
    }
}
