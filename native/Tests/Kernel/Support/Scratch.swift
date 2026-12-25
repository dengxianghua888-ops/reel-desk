// 测试用的临时目录：一律建在 TMPDIR 下（test.sh 把它指到外盘上这次运行的目录），不退回 /tmp。
import Foundation
import Kernel
import SQLite3

struct ScratchError: Error, CustomStringConvertible {
    let description: String
}

func scratchDirectory(_ name: String) throws -> String {
    guard let base = ProcessInfo.processInfo.environment["TMPDIR"], !base.isEmpty else {
        throw ScratchError(description: "没有 TMPDIR；请用 native/scripts/test.sh 跑")
    }
    var template = Array(((base.hasSuffix("/") ? base : base + "/") + "kernel-\(name).XXXXXX").utf8CString)
    guard mkdtemp(&template) != nil else { throw ScratchError(description: "mkdtemp 失败：\(errno)") }
    return String(decoding: template.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
}

/// 绕过 Store 直接改库，模拟损坏。只给测试用。
///
/// `durable: false`：这条连接不等落盘（synchronous=OFF，提交和关库时的检查点都不 fsync）。只用在造测试前提上
/// （改成旧格式、去掉旧库没有的表、改坏日志好让打开时查出来），省下机械盘上每次几十到几百毫秒的等待。写进去的
/// 内容一样，本进程和之后打开的连接读到的也一样；差别只在断电。被测的产品连接一律照常落盘；测崩溃、杀进程、
/// 重开以后还在不在的测试，前提也照常落盘，不用它。
func rawExec(_ path: String, _ sql: String, durable: Bool = true) throws {
    var db: OpaquePointer?
    guard sqlite3_open(path, &db) == SQLITE_OK else { throw ScratchError(description: "打不开 \(path)") }
    defer { sqlite3_close(db) }
    guard sqlite3_exec(db, (durable ? "" : "PRAGMA synchronous=OFF; ") + sql, nil, nil, nil) == SQLITE_OK else {
        throw ScratchError(description: String(cString: sqlite3_errmsg(db)))
    }
}

/// 直接查一个整数。只给测试用。
func rawInt(_ path: String, _ sql: String) throws -> Int64 {
    var db: OpaquePointer?
    guard sqlite3_open(path, &db) == SQLITE_OK else { throw ScratchError(description: "打不开 \(path)") }
    defer { sqlite3_close(db) }
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
        throw ScratchError(description: String(cString: sqlite3_errmsg(db)))
    }
    defer { sqlite3_finalize(stmt) }
    guard sqlite3_step(stmt) == SQLITE_ROW else { throw ScratchError(description: "没有结果：\(sql)") }
    return sqlite3_column_int64(stmt, 0)
}

let second = TimeBase.perSecond

func clip(_ id: String, start: Ticks, length: Ticks, sourceIn: Ticks = 0, asset: String = "a1") -> Clip {
    Clip(id: id, asset: asset, sourceIn: sourceIn, sourceOut: sourceIn + length, start: start)
}

/// 测试用的素材登记：不读文件，身份和媒体属性都是编的。
func importAsset(_ id: String = "a1", duration: Ticks = 120 * second) -> ImportAsset {
    let media = MediaInfo(duration: duration, width: 3840, height: 2160, frameDuration: second / 30,
                          variableFrameRate: true, codec: "hvc1", bitDepth: 10, transfer: "HLG",
                          primaries: "BT.2020", matrix: "BT.2020-NCL", rotation: 90, hasAudio: true)
    return ImportAsset(asset: Asset(id: id, path: "/片/\(id).mov", bookmark: Data([1, 2, 3]), size: 1 << 31,
                                    modified: 1_765_000_000_000_000_000, fingerprint: "00112233aabbccdd",
                                    media: media))
}

/// 测试用的 LUT 登记：格子边长 `size`，没有画面、声音和时长；`change` 用来造不合法的。
func importLUT(_ id: String = "l1", size: Int = 33, change: (inout MediaInfo) -> Void = { _ in }) -> ImportAsset {
    var asset = importAsset(id).asset
    asset.path = "/调色/\(id).cube"
    asset.media = MediaInfo(duration: 0, width: 0, height: 0, frameDuration: 0, variableFrameRate: false, codec: "",
                            bitDepth: 0, transfer: "", primaries: "", matrix: "", rotation: 0, hasAudio: false, lut: size)
    change(&asset.media)
    return ImportAsset(asset: asset)
}

/// 已登记素材 a1（120 秒）的空文档。
func withAsset() throws -> Document {
    var doc = Document()
    _ = try importAsset().apply(to: &doc)
    return doc
}

/// 开发期（还不要求先登记素材时）建的工程库：日志里一条 insert_clip，片段 a 引用没登记的素材 x。
/// 差异照当时内核算出来的样子写（先在内存里登记 x 只为算差异，登记那一步不进日志），再把格式号改成 `diffFormat`。
func writeDevEraProject(_ path: String, diffFormat: String) async throws {
    await (try Engine.open(path)).close()
    var doc = Document()
    _ = try importAsset("x").apply(to: &doc)
    let insert = InsertClip(track: "v1", clip: clip("a", start: 0, length: 4 * second, asset: "x"))
    let diff = try insert.apply(to: &doc)
    let params = String(decoding: try CanonicalJSON.encode(insert), as: UTF8.self)
    let stored = String(decoding: try CanonicalJSON.encode(diff), as: UTF8.self)
    try rawExec(path, "INSERT INTO journal(seq, name, params, actor, diff, at, link) "
                    + "VALUES (1, 'insert_clip', '\(params)', 'user', '\(stored)', 0, 0); "
                    + "UPDATE meta SET value = '\(diffFormat)' WHERE key = 'diff_format'", durable: false)
}

/// 文件的字节和修改时间：核对「没动过」用。
func fileState(_ path: String) throws -> (Data, Date) {
    let data = try Data(contentsOf: URL(fileURLWithPath: path))
    guard let modified = try FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date else {
        throw ScratchError(description: "读不到 \(path) 的修改时间")
    }
    return (data, modified)
}

/// 测试用的换文件：默认是 `importAsset(id)` 那个素材挪到 /新/ 下（大小、指纹一样，修改时间不同）。
func relink(_ id: String, path: String? = nil, size: Int64 = 1 << 31, fingerprint: String = "00112233aabbccdd",
            force: Bool = false, reason: String? = nil) -> RelinkAsset {
    RelinkAsset(id: id, path: path ?? "/新/\(id).mov", bookmark: Data([4, 5]), size: size,
                modified: 1_766_000_000_000_000_000, fingerprint: fingerprint, force: force, reason: reason)
}

extension RelinkAsset {
    /// 换文件之后的素材登记（不经文档）。
    func apply(asset: Asset) -> Asset {
        var a = asset
        (a.path, a.bookmark, a.size, a.modified, a.fingerprint) = (path, bookmark, size, modified, fingerprint)
        return a
    }
}
