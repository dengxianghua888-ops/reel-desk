// 导出的落点：成片不直接写在输出路径上。先在输出目录（同一个卷）里用 mkdtemp 建一个隐藏的私有目录，写入端写进去；
// 写完用 renamex_np(RENAME_EXCL) 原子地挪到输出路径，目标已存在就失败、不覆盖。出错、取消、挪不过去时只删这个
// 私有目录，输出路径上的东西一概不碰——那里可能是导出途中冒出来的同名成片、用户刚拖进来的素材。输出路径上也不会
// 出现写了一半的成片。
//
// 开工前先拦：输出路径解开符号链接后就是文档里某个已登记素材的路径，或者目标已存在、和某个素材是同一个文件
// （设备号加 inode，硬链接也算），就报「这是素材文件，换个名字」。界面和 Agent 都走 Exporter.export，只在这里拦一处。
import Darwin
import Foundation
import Kernel

struct ExportTarget {
    /// 输出路径。
    let final: URL
    /// 私有目录；写入端写的是里面的 `file`。
    let staging: URL
    let file: URL

    /// 开工前查输出路径：是素材就拒绝，已经有东西（文件、目录、悬空的符号链接）就报已存在。
    static func check(_ url: URL, doc: Document) throws {
        let target = canonical(url.path)
        let id = FileID(url.path)
        for asset in doc.assets.values.sorted(by: { $0.id < $1.id }) {
            if canonical(asset.path) == target || (id != nil && FileID(asset.path) == id) {
                throw MediaError.invalid("输出路径 \(url.lastPathComponent) 是素材 \(asset.id) 的原片：这是素材文件，换个名字")
            }
        }
        guard !occupied(url.path) else { throw MediaError.invalid("输出文件已存在：\(url.lastPathComponent)") }
    }

    /// 在输出目录里建私有目录。名字固定长度，不随输出文件名变长。
    static func stage(_ url: URL) throws -> ExportTarget {
        let dir = url.deletingLastPathComponent()
        var template = Array(dir.appendingPathComponent(".editing-agent-export-XXXXXX").path.utf8CString)
        let made = template.withUnsafeMutableBufferPointer { mkdtemp($0.baseAddress!).map { String(cString: $0) } }
        guard let made else {
            throw MediaError.failed("建不了输出文件：在 \(dir.path) 里建临时目录失败（\(String(cString: strerror(errno)))）")
        }
        let staging = URL(fileURLWithPath: made, isDirectory: true)
        return ExportTarget(final: url, staging: staging, file: staging.appendingPathComponent(url.lastPathComponent))
    }

    /// 写完了：原子地挪到输出路径，不覆盖。挪不过去就抛错（私有目录由调用方的 discard 删）。
    func commit() throws {
        guard renamex_np(file.path, final.path, UInt32(RENAME_EXCL)) == 0 else {
            let e = errno
            if e == EEXIST {
                throw MediaError.invalid("输出文件已存在：\(final.lastPathComponent)（导出途中有别的文件放到了这里，没覆盖它，成片没放上去）")
            }
            throw MediaError.failed("成片挪不到输出路径：\(String(cString: strerror(e)))")
        }
    }

    /// 删私有目录（成功挪走后它是空的）。只删自己用 mkdtemp 建的这一个。
    func discard() {
        try? FileManager.default.removeItem(at: staging)
    }

    /// 解开符号链接后的绝对路径。文件不存在时解开父目录，再接上文件名。
    static func canonical(_ path: String) -> String {
        if let r = realpath(path, nil) {
            defer { free(r) }
            return String(cString: r)
        }
        let url = URL(fileURLWithPath: path)
        if let r = realpath(url.deletingLastPathComponent().path, nil) {
            defer { free(r) }
            return URL(fileURLWithPath: String(cString: r)).appendingPathComponent(url.lastPathComponent).path
        }
        return url.standardizedFileURL.path
    }

    /// 路径上有没有东西（不跟符号链接：悬空的链接也算有）。
    static func occupied(_ path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0
    }
}

/// 文件身份：设备号加 inode（跟符号链接）。文件不存在为 nil。
struct FileID: Equatable {
    let device: dev_t
    let inode: ino_t

    init?(_ path: String) {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        device = st.st_dev
        inode = st.st_ino
    }
}
