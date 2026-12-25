// V6 验证 · 命令日志。SQLite，WAL，synchronous=FULL；每条命令一次自动提交。
import SQLite3

private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

final class Journal {
    private var db: OpaquePointer?
    private var insert: OpaquePointer?

    init(path: String, fullfsync: Bool) throws {
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK
        else { throw CommandError("打不开日志库：\(path)") }
        try exec("PRAGMA journal_mode=WAL")
        try exec("PRAGMA synchronous=FULL")
        try exec("PRAGMA fullfsync=\(fullfsync ? "ON" : "OFF")")
        try exec("""
            CREATE TABLE IF NOT EXISTS journal(
              seq INTEGER PRIMARY KEY, at REAL NOT NULL, actor TEXT NOT NULL, command TEXT NOT NULL,
              params TEXT NOT NULL, diff TEXT NOT NULL, undoable INTEGER NOT NULL)
            """)
        guard sqlite3_prepare_v3(db, "INSERT INTO journal(at, actor, command, params, diff, undoable) VALUES(?,?,?,?,?,?)",
                                 -1, UInt32(SQLITE_PREPARE_PERSISTENT), &insert, nil) == SQLITE_OK
        else { throw CommandError("准备语句失败：\(errmsg)") }
    }

    private var errmsg: String { String(cString: sqlite3_errmsg(db)) }

    private func exec(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw CommandError("\(sql) 失败：\(errmsg)") }
    }

    /// 追加一条并提交；返回时已经按 synchronous=FULL 落盘。返回日志序号。
    func append(at: Double, actor: String, command: String, params: [UInt8], diff: [UInt8], undoable: Bool) throws -> Int64 {
        defer { sqlite3_reset(insert); sqlite3_clear_bindings(insert) }
        sqlite3_bind_double(insert, 1, at)
        sqlite3_bind_text(insert, 2, actor, -1, transient)
        sqlite3_bind_text(insert, 3, command, -1, transient)
        params.withUnsafeBufferPointer { b in
            _ = b.baseAddress!.withMemoryRebound(to: CChar.self, capacity: b.count) {
                sqlite3_bind_text(insert, 4, $0, Int32(b.count), transient)
            }
        }
        diff.withUnsafeBufferPointer { b in
            _ = b.baseAddress!.withMemoryRebound(to: CChar.self, capacity: b.count) {
                sqlite3_bind_text(insert, 5, $0, Int32(b.count), transient)
            }
        }
        sqlite3_bind_int(insert, 6, undoable ? 1 : 0)
        guard sqlite3_step(insert) == SQLITE_DONE else { throw CommandError("日志写入失败：\(errmsg)") }
        return sqlite3_last_insert_rowid(db)
    }

    func pragma(_ name: String) -> String {
        var st: OpaquePointer?
        defer { sqlite3_finalize(st) }
        guard sqlite3_prepare_v2(db, "PRAGMA \(name)", -1, &st, nil) == SQLITE_OK, sqlite3_step(st) == SQLITE_ROW,
              let c = sqlite3_column_text(st, 0) else { return "?" }
        return String(cString: c)
    }
}
