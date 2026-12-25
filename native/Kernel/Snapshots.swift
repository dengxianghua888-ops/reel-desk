// 快照：放在工程库旁边的目录 `<库路径>-snapshots/` 里，一份一个文件，不进 SQLite。
//
// 为什么不进库：快照写进同一个库要拿写锁、提交时还要刷盘，前台追加只能等着（验证三最慢 89.7 毫秒、
// 验证六 60–85 毫秒的尖刺，推测就是这个，加上检查点）。放旁路文件后，前台和快照不共用任何锁。
//
// 怎么写（全在后台线程上）：编码 → 写临时文件 → 原子改名成 `<序号 20 位>.snap` → 删掉多余的旧快照
// → 对库做一次 PASSIVE 检查点（不拿写锁，不挡前台追加）。快照文件不刷盘：它只是加速打开的缓存，
// 丢了、写坏了，打开时校验不过就用更旧的一份或从头重放，日志里什么都在。
//
// 文件格式：第一行是头 `{"entry":"…","seq":N,"sum":"…"}`，换行后是状态的 JSON。`sum` 是正文的
// FNV-1a 64 位；`entry` 是日志第 N 条的指纹（命令名、参数、差异、时间）。打开时三样都核对：
// 正文没写坏，序号不超过日志最后一条，日志第 N 条还是写快照时那一条（防断电丢了日志尾巴、
// 之后又写了同序号的新日志）。
import Foundation

/// 快照存的状态：文档加撤销重做两个栈顶。
struct SnapshotState: Codable, Equatable {
    var document: Document
    var history: History
}

struct SnapshotHeader: Codable, Equatable {
    var seq: Int64
    var entry: String
    var sum: String
}

enum SnapshotFile {
    static func directory(for dbPath: String) -> String { dbPath + "-snapshots" }

    static func path(_ dir: String, _ seq: Int64) -> String { dir + "/" + String(format: "%020lld.snap", seq) }

    static func encode(seq: Int64, entry: String, state: SnapshotState) throws -> Data {
        let body = try CanonicalJSON.encode(state)
        let header = SnapshotHeader(seq: seq, entry: entry, sum: hex(fnv1a(body)))
        return try CanonicalJSON.encode(header) + Data("\n".utf8) + body
    }

    /// 读一份快照。头、校验和、正文任何一样不对都抛错。
    static func decode(_ data: Data) throws -> (SnapshotHeader, SnapshotState) {
        guard let newline = data.firstIndex(of: UInt8(ascii: "\n")) else {
            throw KernelError.corrupt("快照没有头")
        }
        let header = try JSONDecoder().decode(SnapshotHeader.self, from: data[data.startIndex..<newline])
        let body = data[data.index(after: newline)...]
        guard hex(fnv1a(body)) == header.sum else { throw KernelError.corrupt("快照校验和不对") }
        return (header, try JSONDecoder().decode(SnapshotState.self, from: body))
    }

    /// 目录里的快照序号，从新到旧。
    static func list(_ dir: String) -> [Int64] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
        return names.compactMap { name in
            guard name.hasSuffix(".snap") else { return nil }
            return Int64(name.dropLast(5))
        }.sorted(by: >)
    }

    /// 日志一条的指纹，快照拿它和日志对上号。
    static func entryFingerprint(name: String, params: String, diff: String, at: Int64) -> String {
        hex(fnv1a(Data("\(name)\n\(params)\n\(diff)\n\(at)".utf8)))
    }

    static func hex(_ v: UInt64) -> String { String(format: "%016llx", v) }
}

/// FNV-1a 64 位。只用来发现写坏和对号，不防有意篡改。
func fnv1a(_ bytes: some Sequence<UInt8>) -> UInt64 {
    var h: UInt64 = 0xCBF2_9CE4_8422_2325
    for b in bytes { h = (h ^ UInt64(b)) &* 0x0000_0100_0000_01B3 }
    return h
}

/// 后台写快照、做检查点。自己一个串行队列、自己一个 SQLite 连接（只用来做检查点）。
final class SnapshotWriter: @unchecked Sendable {
    // 下面的可变状态只在 `queue` 上读写；`error` 另用锁保护。
    private let queue = DispatchQueue(label: "editing-agent.kernel.snapshot", qos: .utility)
    private let db: Connection
    private let dir: String
    private let keep: Int
    private let probe: (@Sendable (Int64) -> Void)?
    private let lock = NSLock()
    private var error: String?
    private var closed = false

    init(dbPath: String, keep: Int, probe: (@Sendable (Int64) -> Void)?) throws {
        db = try Connection(path: dbPath)
        try Store.configure(db)
        dir = SnapshotFile.directory(for: dbPath)
        self.keep = keep
        self.probe = probe
    }

    /// 最近一次快照失败的原因。
    var lastError: String? {
        lock.lock()
        defer { lock.unlock() }
        return error
    }

    /// 排队写一份快照，立即返回。`state` 是值类型，这里拿到的是这一刻的副本（写时复制，不拷贝）。
    func submit(seq: Int64, entry: String, state: SnapshotState) {
        queue.async { self.write(seq: seq, entry: entry, state: state) }
    }

    /// 等排队的快照都写完。
    func drain() {
        queue.sync {}
    }

    func close() {
        queue.sync {
            guard !closed else { return }
            closed = true
            // 收尾时把 WAL 并回主文件；失败也不要紧，下次打开 SQLite 会自己恢复。
            _ = try? db.scalar("PRAGMA wal_checkpoint(PASSIVE)")
            db.close()
        }
    }

    private func write(seq: Int64, entry: String, state: SnapshotState) {
        guard !closed else { return }
        do {
            let data = try SnapshotFile.encode(seq: seq, entry: entry, state: state)
            let final = SnapshotFile.path(dir, seq)
            let temporary = final + ".tmp"
            guard FileManager.default.createFile(atPath: temporary, contents: data) else {
                throw KernelError.invalid("写不了 \(temporary)")
            }
            probe?(seq)
            guard rename(temporary, final) == 0 else { throw KernelError.invalid("改名失败：errno \(errno)") }
            for old in SnapshotFile.list(dir).dropFirst(keep) {
                unlink(SnapshotFile.path(dir, old))
            }
            // PASSIVE 不拿写锁，不挡前台追加。
            try db.scalar("PRAGMA wal_checkpoint(PASSIVE)")
            setError(nil)
        } catch {
            setError("第 \(seq) 条的快照没写成：\(error)")
        }
    }

    private func setError(_ message: String?) {
        lock.lock()
        error = message
        lock.unlock()
    }
}
