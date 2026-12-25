// SQLite 的薄封装：只放内核用到的几样。连接和语句都不是线程安全的，各自只在一个线程上用。
import Foundation
import SQLite3

/// SQLITE_TRANSIENT：让 SQLite 立即复制绑定的字节。
private var transient: sqlite3_destructor_type { unsafeBitCast(-1, to: sqlite3_destructor_type.self) }

final class Connection {
    private(set) var handle: OpaquePointer?

    /// 打开库；不存在就建。`readOnly` 时只读打开（SQLITE_OPEN_READONLY）：不建文件，写不进去，关闭时也不做
    /// 检查点，库文件和 -wal 一个字节不动（-shm 不在时 SQLite 会在旁边建一个，所以只对复制出来的那份用）。
    init(path: String, readOnly: Bool = false) throws {
        var db: OpaquePointer?
        let flags = (readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE) | SQLITE_OPEN_NOMUTEX
        let rc = sqlite3_open_v2(path, &db, flags, nil)
        guard rc == SQLITE_OK, let db else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "无法打开"
            sqlite3_close_v2(db)
            throw KernelError.sqlite(code: rc, message: "\(message)（\(path)）")
        }
        handle = db
        // 锁冲突时短睡重试，不用默认的毫秒级退避：快照线程写库时，追加命令最多多等几十微秒。
        sqlite3_busy_handler(db, { _, attempt in
            if attempt >= 100_000 { return 0 }  // 约 5 秒仍拿不到锁就放弃。
            usleep(50)
            return 1
        }, nil)
    }

    deinit { close() }

    func close() {
        guard let h = handle else { return }
        sqlite3_close_v2(h)
        handle = nil
    }

    func error(_ rc: Int32) -> KernelError {
        .sqlite(code: rc, message: handle.map { String(cString: sqlite3_errmsg($0)) } ?? "连接已关闭")
    }

    /// 上一条语句改了几行。
    var changes: Int { Int(sqlite3_changes(handle)) }

    func exec(_ sql: String) throws {
        let rc = sqlite3_exec(handle, sql, nil, nil, nil)
        guard rc == SQLITE_OK else { throw error(rc) }
    }

    /// 执行一句 PRAGMA 之类的语句，返回第一行第一列（没有就是 nil）。
    @discardableResult
    func scalar(_ sql: String) throws -> String? {
        let s = try prepare(sql)
        defer { s.finalize() }
        guard try s.step() else { return nil }
        return s.text(0)
    }

    func prepare(_ sql: String) throws -> Statement {
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v3(handle, sql, -1, UInt32(SQLITE_PREPARE_PERSISTENT), &stmt, nil)
        guard rc == SQLITE_OK, let stmt else { throw error(rc) }
        return Statement(stmt, connection: self)
    }

    /// 把这个库整个复制进 `dest`（SQLite 在线备份，一步做完）。这条连接开着读事务时，复制的就是那个读快照。
    func backup(into dest: Connection) throws {
        guard let b = sqlite3_backup_init(dest.handle, "main", handle, "main") else {
            throw dest.error(sqlite3_errcode(dest.handle))
        }
        let rc = sqlite3_backup_step(b, -1)
        sqlite3_backup_finish(b)
        guard rc == SQLITE_DONE else { throw error(rc) }
    }
}

final class Statement {
    private var handle: OpaquePointer?
    private unowned let connection: Connection

    init(_ handle: OpaquePointer, connection: Connection) {
        self.handle = handle
        self.connection = connection
    }

    deinit { finalize() }

    func finalize() {
        guard let h = handle else { return }
        sqlite3_finalize(h)
        handle = nil
    }

    /// 清掉上一次的结果和绑定，准备再用。
    func reset() {
        sqlite3_reset(handle)
        sqlite3_clear_bindings(handle)
    }

    func bind(_ i: Int32, _ v: Int64) throws {
        try check(sqlite3_bind_int64(handle, i, v))
    }

    func bind(_ i: Int32, _ v: String) throws {
        try check(sqlite3_bind_text(handle, i, v, -1, transient))
    }

    /// 绑定为 TEXT（JSON 用这个，sqlite3 命令行里能直接读）。
    func bindText(_ i: Int32, _ v: Data) throws {
        try v.withUnsafeBytes { buf in
            guard let p = buf.baseAddress?.assumingMemoryBound(to: CChar.self) else {
                return try check(sqlite3_bind_text(handle, i, "", 0, transient))
            }
            try check(sqlite3_bind_text(handle, i, p, Int32(buf.count), transient))
        }
    }

    func bindNull(_ i: Int32) throws {
        try check(sqlite3_bind_null(handle, i))
    }

    /// 走一步。有一行结果返回 true，执行完返回 false。
    func step() throws -> Bool {
        let rc = sqlite3_step(handle)
        if rc == SQLITE_ROW { return true }
        if rc == SQLITE_DONE { return false }
        throw connection.error(rc)
    }

    func int64(_ col: Int32) -> Int64 { sqlite3_column_int64(handle, col) }

    func isNull(_ col: Int32) -> Bool { sqlite3_column_type(handle, col) == SQLITE_NULL }

    func text(_ col: Int32) -> String? {
        guard let p = sqlite3_column_text(handle, col) else { return nil }
        return String(cString: p)
    }

    /// TEXT 或 BLOB 列的原始字节。
    func data(_ col: Int32) -> Data {
        // 先取指针再取长度，SQLite 文档要求的顺序。
        let p = sqlite3_column_blob(handle, col)
        let n = Int(sqlite3_column_bytes(handle, col))
        guard n > 0, let p else { return Data() }
        return Data(bytes: p, count: n)
    }

    private func check(_ rc: Int32) throws {
        guard rc == SQLITE_OK else { throw connection.error(rc) }
    }
}
