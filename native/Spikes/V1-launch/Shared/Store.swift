// 作品库：SQLite。快照 + 日志尾巴，重开时读最近一个快照再重放日志。
import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

struct StoreError: Error, CustomStringConvertible {
    let description: String
}

struct ProjectRow: Hashable {
    let id: Int64
    let name: String
    let updated: Double
    let clips: Int
    let seconds: Double
}

final class Store {
    private var db: OpaquePointer?

    init(path: String) throws {
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK else {
            throw StoreError(description: "打不开作品库 \(path)")
        }
        try exec("PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL;")
    }

    /// 从内存里的库文件字节打开（`open --stdin` 启动时用：系统启动服务拉起的进程读外接盘要隐私授权，
    /// 测试时没人点「允许」，只好由 `open` 把库文件接到标准输入上）。
    init(bytes: Data) throws {
        guard sqlite3_open_v2(":memory:", &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK,
              let buf = sqlite3_malloc64(UInt64(bytes.count))?.assumingMemoryBound(to: UInt8.self) else {
            throw StoreError(description: "打不开内存库")
        }
        bytes.copyBytes(to: buf, count: bytes.count)
        if bytes.count > 19 { buf[18] = 1; buf[19] = 1 } // WAL 头改回回滚日志，内存库不支持 WAL
        let flags = UInt32(SQLITE_DESERIALIZE_FREEONCLOSE | SQLITE_DESERIALIZE_RESIZEABLE)
        guard sqlite3_deserialize(db, "main", buf, Int64(bytes.count), Int64(bytes.count), flags) == SQLITE_OK else {
            throw StoreError(description: "库文件字节解不开")
        }
    }

    deinit { sqlite3_close(db) }

    func exec(_ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK {
            let msg = err.map { String(cString: $0) } ?? "?"
            sqlite3_free(err)
            throw StoreError(description: "SQL 失败：\(msg)")
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK, let st else {
            throw StoreError(description: "SQL 准备失败：\(String(cString: sqlite3_errmsg(db)))")
        }
        return st
    }

    func createSchema() throws {
        try exec("""
        CREATE TABLE IF NOT EXISTS projects(id INTEGER PRIMARY KEY, name TEXT NOT NULL, updated REAL NOT NULL,
            clips INTEGER NOT NULL, seconds REAL NOT NULL);
        CREATE INDEX IF NOT EXISTS projects_updated ON projects(updated DESC);
        CREATE TABLE IF NOT EXISTS snapshots(project INTEGER NOT NULL, seq INTEGER NOT NULL, data BLOB NOT NULL,
            PRIMARY KEY(project, seq));
        CREATE TABLE IF NOT EXISTS journal(project INTEGER NOT NULL, seq INTEGER NOT NULL, ts REAL NOT NULL,
            actor TEXT NOT NULL, name TEXT NOT NULL, args BLOB NOT NULL, PRIMARY KEY(project, seq));
        CREATE TABLE IF NOT EXISTS posters(project INTEGER PRIMARY KEY, playhead INTEGER NOT NULL, jpeg BLOB NOT NULL);
        CREATE TABLE IF NOT EXISTS app_state(key TEXT PRIMARY KEY, value TEXT NOT NULL);
        """)
    }

    // MARK: 启动路径上的读

    func listProjects(limit: Int = 1000) throws -> [ProjectRow] {
        let st = try prepare("SELECT id, name, updated, clips, seconds FROM projects ORDER BY updated DESC LIMIT ?")
        defer { sqlite3_finalize(st) }
        sqlite3_bind_int(st, 1, Int32(limit))
        var rows: [ProjectRow] = []
        while sqlite3_step(st) == SQLITE_ROW {
            rows.append(ProjectRow(id: sqlite3_column_int64(st, 0), name: String(cString: sqlite3_column_text(st, 1)),
                                   updated: sqlite3_column_double(st, 2), clips: Int(sqlite3_column_int(st, 3)),
                                   seconds: sqlite3_column_double(st, 4)))
        }
        return rows
    }

    func state(_ key: String) throws -> String? {
        let st = try prepare("SELECT value FROM app_state WHERE key = ?")
        defer { sqlite3_finalize(st) }
        sqlite3_bind_text(st, 1, key, -1, SQLITE_TRANSIENT)
        return sqlite3_step(st) == SQLITE_ROW ? String(cString: sqlite3_column_text(st, 0)) : nil
    }

    func setState(_ key: String, _ value: String) throws {
        let st = try prepare("INSERT OR REPLACE INTO app_state(key, value) VALUES(?, ?)")
        defer { sqlite3_finalize(st) }
        sqlite3_bind_text(st, 1, key, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(st, 2, value, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(st) == SQLITE_DONE else { throw StoreError(description: "写 app_state 失败") }
    }

    /// 读最近一个快照，再按顺序重放它之后的日志。返回作品和最后一条日志的序号。
    func loadProject(id: Int64) throws -> (project: Project, lastSeq: Int64, replayed: Int) {
        let st = try prepare("SELECT seq, data FROM snapshots WHERE project = ? ORDER BY seq DESC LIMIT 1")
        sqlite3_bind_int64(st, 1, id)
        guard sqlite3_step(st) == SQLITE_ROW else { sqlite3_finalize(st); throw StoreError(description: "作品 \(id) 没有快照") }
        let snapSeq = sqlite3_column_int64(st, 0)
        let data = Data(bytes: sqlite3_column_blob(st, 1), count: Int(sqlite3_column_bytes(st, 1)))
        sqlite3_finalize(st)
        var project = try JSONDecoder().decode(Project.self, from: data)

        let jt = try prepare("SELECT seq, args FROM journal WHERE project = ? AND seq > ? ORDER BY seq")
        defer { sqlite3_finalize(jt) }
        sqlite3_bind_int64(jt, 1, id)
        sqlite3_bind_int64(jt, 2, snapSeq)
        var last = snapSeq
        var replayed = 0
        let decoder = JSONDecoder()
        while sqlite3_step(jt) == SQLITE_ROW {
            last = sqlite3_column_int64(jt, 0)
            let args = Data(bytes: sqlite3_column_blob(jt, 1), count: Int(sqlite3_column_bytes(jt, 1)))
            try project.apply(try decoder.decode(Command.self, from: args))
            replayed += 1
        }
        return (project, last, replayed)
    }

    func poster(project: Int64) throws -> (playhead: Int64, jpeg: Data)? {
        let st = try prepare("SELECT playhead, jpeg FROM posters WHERE project = ?")
        defer { sqlite3_finalize(st) }
        sqlite3_bind_int64(st, 1, project)
        guard sqlite3_step(st) == SQLITE_ROW else { return nil }
        return (sqlite3_column_int64(st, 0), Data(bytes: sqlite3_column_blob(st, 1), count: Int(sqlite3_column_bytes(st, 1))))
    }

    // MARK: 写

    /// 追加一条日志：落盘（WAL + synchronous=FULL）后才返回。
    func append(project: Int64, seq: Int64, actor: String, command: Command) throws {
        let args = try JSONEncoder().encode(command)
        let st = try prepare("INSERT INTO journal(project, seq, ts, actor, name, args) VALUES(?,?,?,?,?,?)")
        defer { sqlite3_finalize(st) }
        sqlite3_bind_int64(st, 1, project)
        sqlite3_bind_int64(st, 2, seq)
        sqlite3_bind_double(st, 3, Date().timeIntervalSince1970)
        sqlite3_bind_text(st, 4, actor, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(st, 5, command.name, -1, SQLITE_TRANSIENT)
        args.withUnsafeBytes { _ = sqlite3_bind_blob(st, 6, $0.baseAddress, Int32(args.count), SQLITE_TRANSIENT) }
        guard sqlite3_step(st) == SQLITE_DONE else {
            throw StoreError(description: "写日志失败：\(String(cString: sqlite3_errmsg(db)))")
        }
    }

    func saveProjectRow(_ p: Project, updated: Double) throws {
        let st = try prepare("INSERT OR REPLACE INTO projects(id, name, updated, clips, seconds) VALUES(?,?,?,?,?)")
        defer { sqlite3_finalize(st) }
        sqlite3_bind_int64(st, 1, p.id)
        sqlite3_bind_text(st, 2, p.name, -1, SQLITE_TRANSIENT)
        sqlite3_bind_double(st, 3, updated)
        sqlite3_bind_int(st, 4, Int32(p.clipCount))
        sqlite3_bind_double(st, 5, Double(p.duration) / Double(ticksPerSecond))
        guard sqlite3_step(st) == SQLITE_DONE else { throw StoreError(description: "写作品失败") }
    }

    func saveSnapshot(_ p: Project, seq: Int64) throws {
        let data = try JSONEncoder().encode(p)
        let st = try prepare("INSERT OR REPLACE INTO snapshots(project, seq, data) VALUES(?,?,?)")
        defer { sqlite3_finalize(st) }
        sqlite3_bind_int64(st, 1, p.id)
        sqlite3_bind_int64(st, 2, seq)
        data.withUnsafeBytes { _ = sqlite3_bind_blob(st, 3, $0.baseAddress, Int32(data.count), SQLITE_TRANSIENT) }
        guard sqlite3_step(st) == SQLITE_DONE else { throw StoreError(description: "写快照失败") }
    }

    func savePoster(project: Int64, playhead: Int64, jpeg: Data) throws {
        let st = try prepare("INSERT OR REPLACE INTO posters(project, playhead, jpeg) VALUES(?,?,?)")
        defer { sqlite3_finalize(st) }
        sqlite3_bind_int64(st, 1, project)
        sqlite3_bind_int64(st, 2, playhead)
        jpeg.withUnsafeBytes { _ = sqlite3_bind_blob(st, 3, $0.baseAddress, Int32(jpeg.count), SQLITE_TRANSIENT) }
        guard sqlite3_step(st) == SQLITE_DONE else { throw StoreError(description: "写封面帧失败") }
    }
}
