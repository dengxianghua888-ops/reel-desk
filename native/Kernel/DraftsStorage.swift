import Foundation

extension Drafts {
    /// 建草稿旁表。新建工程库时和升到 clip-v3 时调用（StoreFormat.swift），都在那个事务里。closed_by 是采用或
    /// 丢弃它的执行者（clip-v5 起；之前关掉的为空）。
    static func createTables(_ db: Connection) throws {
        try db.exec("""
            CREATE TABLE IF NOT EXISTS draft(
              id INTEGER PRIMARY KEY, actor TEXT NOT NULL, baseline INTEGER NOT NULL, status TEXT NOT NULL,
              title TEXT NOT NULL, conflicts TEXT, seq INTEGER NOT NULL, at INTEGER NOT NULL, closed_by TEXT);
            CREATE INDEX IF NOT EXISTS draft_live ON draft(status) WHERE status IN ('open', 'pending');
            CREATE TABLE IF NOT EXISTS draft_step(
              draft INTEGER NOT NULL, n INTEGER NOT NULL, name TEXT NOT NULL, params TEXT NOT NULL,
              diff TEXT NOT NULL, PRIMARY KEY (draft, n)) WITHOUT ROWID;
            """)
    }

    enum Arg {
        case int(Int64)
        case text(String)
        case null
    }

    func insert(_ step: Draft.Step, n: Int, into draft: Int64) throws {
        try run("INSERT INTO draft_step(draft, n, name, params, diff) VALUES (?, ?, ?, ?, ?)",
                [.int(draft), .int(Int64(n)), .text(step.name), .text(step.params), .text(step.diffText)])
    }

    /// 一个事务：里面的改动一起落盘（一次 fsync），出错就都不落。
    func write(_ body: () throws -> Void) throws {
        try store.db.exec("BEGIN IMMEDIATE")
        do {
            try body()
            try store.db.exec("COMMIT")
        } catch {
            try? store.db.exec("ROLLBACK")
            throw error
        }
    }

    func run(_ sql: String, _ args: [Arg]) throws {
        let s = try store.db.prepare(sql)
        defer { s.finalize() }
        for (i, a) in args.enumerated() {
            switch a {
            case .int(let v): try s.bind(Int32(i + 1), v)
            case .text(let v): try s.bind(Int32(i + 1), v)
            case .null: try s.bindNull(Int32(i + 1))
            }
        }
        _ = try s.step()
    }
}
