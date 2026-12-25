// 导入的创作条目：作品库目录下一个普通的 creative.sqlite，方法、风格卡、助手、模板共用一张表。
//
// - 只写这一个文件（旁边有 -wal、-shm），不碰 methods.json、style-cards.json、assistants.json。
// - 格式版本记在 user_version，现在是 1；别的版本一律拒绝。以后要升级，先照工程库那样留底（FormatBackup）。
// - 每次操作各开一条连接，用完就关。文件不在时读回空、不建文件，第一次 `add` 才建。建表和写入在同一个事务里，
//   中途被杀就是一条没有，下次接着建；几处同时写靠 BEGIN IMMEDIATE 排队。
import Foundation
import SQLite3

public struct CreativeStore: Sendable {
    /// 要加的一条。`sha256` 是这一项的摘要，已含类型、原 ID 和正文，去重看它，再逐字节核对正文；`localID` 由调用方起好；
    /// `envelope` 是这一项的规范 JSON，原样存，再导出就是它。格式里的数是双精度，0.1 和 0.10000000000000001 是同一个数，
    /// 规范 JSON 一样，算同一份。
    public typealias Entry = (sha256: String, kind: String, localID: String, envelope: Data)

    public struct Item: Sendable, Equatable {
        public let localID, kind: String
        public let envelope: Data
        public let enabled: Bool
        /// Unix 时间，毫秒。
        public let importedAt: Int64
    }

    public let path: String

    public init(directory: String) { path = directory + "/creative.sqlite" }

    /// 整包一个事务，返回时已落盘，新加的一律停用。按传入顺序回每条的本机 ID；已有的不再存，回它原来的本机 ID。
    public func add(_ entries: [Entry]) throws -> [(localID: String, isNew: Bool)] {
        guard !entries.isEmpty else { return [] }
        return try Self.add(entries, to: Connection(path: path))
    }

    /// 中途抛错时事务还开着，这条连接要丢掉（关连接时 SQLite 自己回滚）。
    static func add(_ entries: [Entry], to db: Connection) throws -> [(localID: String, isNew: Bool)] {
        _ = try isCreated(db)
        try configure(db)
        try db.exec("BEGIN IMMEDIATE")
        if try !isCreated(db) {
            try db.exec("""
                CREATE TABLE item(
                  seq INTEGER PRIMARY KEY, sha256 TEXT NOT NULL UNIQUE, kind TEXT NOT NULL,
                  local_id TEXT NOT NULL UNIQUE, envelope TEXT NOT NULL,
                  enabled INTEGER NOT NULL DEFAULT 0, imported_at INTEGER NOT NULL);
                PRAGMA user_version=1;
                """)
        }
        let insert = try db.prepare(
            "INSERT OR IGNORE INTO item(sha256, kind, local_id, envelope, imported_at) VALUES (?, ?, ?, ?, ?)")
        let find = try db.prepare("SELECT local_id, envelope FROM item WHERE sha256 = ?")
        defer { insert.finalize(); find.finalize() }
        let added = try entries.map { entry in
            insert.reset()
            try insert.bind(1, entry.sha256)
            try insert.bind(2, entry.kind)
            try insert.bind(3, entry.localID)
            try insert.bindText(4, entry.envelope)
            try insert.bind(5, Store.nowMillis())
            _ = try insert.step()
            if db.changes == 1 { return (localID: entry.localID, isNew: true) }
            find.reset()
            try find.bind(1, entry.sha256)
            guard try find.step(), let known = find.text(0) else { throw KernelError.invalid("没写进去：\(entry.localID)") }
            guard find.data(1) == entry.envelope else { throw KernelError.corrupt("创作条目 \(known) 的摘要和正文对不上") }
            return (localID: known, isNew: false)
        }
        try db.exec("COMMIT")
        return added
    }

    /// 全部条目，按导入先后。
    public func items() throws -> [Item] {
        guard let db = try existing() else { return [] }
        defer { db.close() }
        let s = try db.prepare("SELECT local_id, kind, envelope, enabled, imported_at FROM item ORDER BY seq")
        defer { s.finalize() }
        var out: [Item] = []
        while try s.step() {
            out.append(Item(localID: s.text(0) ?? "", kind: s.text(1) ?? "", envelope: s.data(2),
                            enabled: s.int64(3) != 0, importedAt: s.int64(4)))
        }
        return out
    }

    public func setEnabled(_ localID: String, _ enabled: Bool) throws {
        let missing = KernelError.invalid("没有这个创作条目：\(localID)")
        guard let db = try existing() else { throw missing }
        try Self.configure(db)
        let s = try db.prepare("UPDATE item SET enabled = ? WHERE local_id = ?")
        defer { s.finalize() }
        try s.bind(1, enabled ? 1 : 0)
        try s.bind(2, localID)
        _ = try s.step()
        guard db.changes == 1 else { throw missing }
    }

    /// 文件不在、或者还没建好表时回 nil。
    private func existing() throws -> Connection? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        let db = try Connection(path: path)
        return try Self.isCreated(db) ? db : nil
    }

    /// 放在 `configure` 之前查：不是本版本的库就停在这里，不往里写。用读写连接查，首建时被杀留下的热日志只读连接
    /// 回滚不了。版本号和表数在一条语句里读，免得中间插进别人的首建。
    private static func isCreated(_ db: Connection) throws -> Bool {
        let s = try db.prepare("SELECT user_version, (SELECT count(*) FROM sqlite_master) FROM pragma_user_version")
        defer { s.finalize() }
        _ = try s.step()
        let version = s.int64(0)
        guard version == 1 || version == 0 && s.int64(1) == 0 else {
            throw KernelError.corrupt("创作库的格式版本是 \(version)，本版本只认 1。可能是更新版本的程序建的，请用新版本打开")
        }
        return version == 1
    }

    /// 新库第一次切 WAL 时别处正好在写，SQLite 不走忙等、当场报忙，所以在这里重试（约 5 秒，和连接的忙等一样）。
    private static func configure(_ db: Connection) throws {
        for attempt in 1... {
            do { return try Store.configure(db) } catch KernelError.sqlite(SQLITE_BUSY, _) where attempt < 1000 { usleep(5000) }
        }
    }
}
