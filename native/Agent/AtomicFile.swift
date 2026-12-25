// Agent 自己的小文件（助手库 assistants.json、作品目录里的记忆账本和评审记录）怎么读写，只有这一处：
//
// - 都是 JSON，顶上带格式名和版本号：{"format": "...", "version": N, ...}。
// - 写：先写同目录的临时文件、fsync，再改名、fsync 目录，返回时已落盘（不变量第 5 条）；中途崩了，
//   旧文件还在，不会只写一半。
// - 读：文件不在回 nil；格式名不对、读不懂、是更新的版本写的，都报错，调用方不覆盖（用户的数据不丢）。
// 同步读写，文件都很小。别在 Swift 并发线程池里同步等外接盘授权：界面在自己的队列上调，记忆账本在它的 actor 上。
import Foundation

enum StoredFileError: Error, Equatable {
    /// 更新的版本写的。
    case newer(Int)
    case unreadable(String)
    case io(String)
}

enum AtomicFile {
    /// 读带格式名和版本号的 JSON：回版本号和原始字节；文件不在回 nil。
    static func read(_ path: String, format: String, maxVersion: Int) throws -> (version: Int, data: Data)? {
        guard let data = FileManager.default.contents(atPath: path) else {
            if FileManager.default.fileExists(atPath: path) { throw StoredFileError.io("读不了 \(path)") }
            return nil
        }
        let head: JSONValue
        do { head = try JSONValue.parse(data) } catch { throw StoredFileError.unreadable("\(error)") }
        guard head["format"]?.stringValue == format, let v = head["version"]?.intValue else {
            throw StoredFileError.unreadable("不是 \(format) 文件")
        }
        guard v <= maxVersion else { throw StoredFileError.newer(Int(v)) }
        return (Int(v), data)
    }

    /// 解码，读不懂报 `unreadable`。
    static func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do { return try JSONDecoder().decode(type, from: data) } catch { throw StoredFileError.unreadable("\(error)") }
    }

    static func encode(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        do { return try encoder.encode(value) } catch { throw StoredFileError.io("\(error)") }
    }

    /// 原子地写：临时文件、fsync、改名、fsync 目录。目录不在就建。
    static func write(_ data: Data, to path: String) throws {
        let dir = (path as NSString).deletingLastPathComponent
        do { try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true) } catch {
            throw StoredFileError.io("建不了 \(dir)：\(error)")
        }
        let name = (path as NSString).lastPathComponent
        let tmp = (dir as NSString).appendingPathComponent(".\(name).\(UUID().uuidString).tmp")
        let fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL, 0o644)
        guard fd >= 0 else { throw StoredFileError.io("建不了临时文件：\(String(cString: strerror(errno)))") }
        let wrote = data.withUnsafeBytes { buf -> Bool in
            var off = 0
            while off < buf.count {
                let n = Darwin.write(fd, buf.baseAddress! + off, buf.count - off)
                if n <= 0 { return false }
                off += n
            }
            return true
        }
        let synced = fsync(fd) == 0
        close(fd)
        guard wrote, synced, rename(tmp, path) == 0 else {
            let reason = String(cString: strerror(errno))
            unlink(tmp)
            throw StoredFileError.io("写不进 \(path)：\(reason)")
        }
        let dfd = open(dir, O_RDONLY)
        if dfd >= 0 {
            fsync(dfd)
            close(dfd)
        }
    }
}
