// 作品库：一个目录，管全部作品。产品默认在系统盘的应用支持目录（`Library.defaultDirectory`），
// 测试用临时目录。
//
//   <库目录>/library.sqlite           作品表：id、名字、建立时间、最近打开时间、封面帧路径、删除时间；
//                                     旧作品导入表（legacy_imports，LegacyRecords.swift）；
//                                     从包新建时「导入中」的作品（package_imports，ProjectPackage.swift）
//   <库目录>/package-import/<id>/     从包新建时的暂存（ProjectPackage.swift）
//   <库目录>/projects/<id>/project.sqlite（加 -wal、-shm、-snapshots/）   一个作品的工程库
//   <库目录>/projects/<id>/backups/<旧格式名>-<北京时间>/   格式升级前的留底（FormatBackup.swift），不自动删
//
// - 列表一次查询出来（启动时界面直接用），按最近打开排序，有索引，耗时不随作品数明显上涨。
// - 删除只做标记（红线：不硬删用户数据），作品文件原样留着，`restore` 能找回；内核没有清除的路。
// - 封面帧图片由界面写（建议放 `projectDirectory(id)/cover.jpg`），内核只存路径。
// - 同一个作品同一时间只能开一个 `Engine`，由调用方保证（应用里界面和 Agent 共用同一个）。
// - 作品表也是 WAL + synchronous=FULL；方法可以从任何线程调用，内部用锁串行。
import Foundation

public final class Library: @unchecked Sendable {
    /// 作品列表里的一项。
    public struct Item: Sendable, Equatable {
        public let id: String
        public let name: String
        /// Unix 时间，毫秒。
        public let createdAt: Int64
        /// 最近打开时间，Unix 毫秒；新建后还没打开过时等于建立时间。
        public let openedAt: Int64
        /// 封面帧图片的路径；没有时为 nil。
        public let cover: String?
    }

    public let directory: String
    let db: Connection
    private let lock = NSLock()
    private var closed = false

    /// 产品默认的库目录：`~/Library/Application Support/剪辑Agent/`。
    public static var defaultDirectory: String {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support")
        return base.appendingPathComponent("剪辑Agent").path
    }

    /// 打开库目录；不存在就建。作品表眼下没有格式版本号和升级步骤；第一次真要升级时，在那一单里加版本号，
    /// 升级前照工程库那样先留底（`FormatBackup.save`）。
    public static func open(_ directory: String) throws -> Library {
        try FileManager.default.createDirectory(atPath: directory + "/projects", withIntermediateDirectories: true)
        let db = try Connection(path: directory + "/library.sqlite")
        try Store.configure(db)
        try db.exec("PRAGMA wal_autocheckpoint=1000")
        try db.exec("""
            CREATE TABLE IF NOT EXISTS projects(
              id TEXT PRIMARY KEY, name TEXT NOT NULL, created_at INTEGER NOT NULL, opened_at INTEGER NOT NULL,
              cover TEXT, deleted_at INTEGER) WITHOUT ROWID;
            CREATE INDEX IF NOT EXISTS projects_recent ON projects(deleted_at, opened_at DESC);
            CREATE TABLE IF NOT EXISTS legacy_imports(
              work TEXT PRIMARY KEY, revision TEXT NOT NULL, project TEXT NOT NULL, done INTEGER NOT NULL,
              last_seq INTEGER NOT NULL, losses TEXT NOT NULL, started_at INTEGER NOT NULL, finished_at INTEGER)
              WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS package_imports(project TEXT PRIMARY KEY, started_at INTEGER NOT NULL)
              WITHOUT ROWID;
            """)
        let library = Library(directory: directory, db: db)
        try library.recoverPackageImports()
        return library
    }

    private init(directory: String, db: Connection) {
        self.directory = directory
        self.db = db
    }

    deinit { close() }

    /// 作品的目录。
    public func projectDirectory(_ id: String) -> String { directory + "/projects/" + id }

    /// 作品的工程库文件。
    public func projectPath(_ id: String) -> String { projectDirectory(id) + "/project.sqlite" }

    // MARK: 查

    /// 没删的作品，最近打开的在前。一次查询。从包新建、还在导入中的不算。
    public func list() throws -> [Item] {
        try query("WHERE deleted_at IS NULL AND \(Self.notImporting) ORDER BY opened_at DESC, id")
    }

    /// 标记删除了的作品，最近删的在前。
    public func deleted() throws -> [Item] {
        try query("WHERE deleted_at IS NOT NULL AND \(Self.notImporting) ORDER BY deleted_at DESC, id")
    }

    private static let notImporting = "id NOT IN (SELECT project FROM package_imports)"

    private func query(_ tail: String) throws -> [Item] {
        try locked {
            let s = try db.prepare("SELECT id, name, created_at, opened_at, cover FROM projects \(tail)")
            defer { s.finalize() }
            var out: [Item] = []
            while try s.step() {
                out.append(Item(id: s.text(0) ?? "", name: s.text(1) ?? "", createdAt: s.int64(2),
                                openedAt: s.int64(3), cover: s.isNull(4) ? nil : s.text(4)))
            }
            return out
        }
    }

    // MARK: 增删改

    /// 新建一个作品，只登记，工程库在第一次打开时建。
    @discardableResult
    public func create(name: String) throws -> Item {
        try create(names: [name])[0]
    }

    /// 一次新建多个作品，一个事务（导入旧作品时用）。
    public func create(names: [String]) throws -> [Item] {
        try create(names: names, register: { $0 })
    }

    /// 从包新建时，作品和导入登记在同一个事务里落盘。
    func create<T>(names: [String], register: (Item) throws -> T) throws -> [T] {
        try locked {
            for name in names { try Self.checkName(name) }
            let now = Store.nowMillis()
            let items = names.map { Item(id: UUID().uuidString.lowercased(), name: $0, createdAt: now, openedAt: now,
                                         cover: nil) }
            var registered: [T] = []
            try transaction {
                let s = try db.prepare("INSERT INTO projects(id, name, created_at, opened_at) VALUES (?, ?, ?, ?)")
                defer { s.finalize() }
                for item in items {
                    s.reset()
                    try s.bind(1, item.id)
                    try s.bind(2, item.name)
                    try s.bind(3, item.createdAt)
                    try s.bind(4, item.openedAt)
                    _ = try s.step()
                    registered.append(try register(item))
                }
            }
            return registered
        }
    }

    public func rename(_ id: String, to name: String) throws {
        try Self.checkName(name)
        try update(id, "UPDATE projects SET name = ? WHERE id = ? AND deleted_at IS NULL", [name])
    }

    /// 记下封面帧图片的路径（图片由界面写）；传 nil 清掉。
    public func setCover(_ id: String, path: String?) throws {
        try update(id, "UPDATE projects SET cover = ? WHERE id = ?", [path])
    }

    /// 标记删除。作品文件一个不动，`restore` 能找回。
    public func delete(_ id: String) throws {
        try update(id, "UPDATE projects SET deleted_at = ? WHERE id = ? AND deleted_at IS NULL", [Store.nowMillis()])
    }

    public func restore(_ id: String) throws {
        try update(id, "UPDATE projects SET deleted_at = NULL WHERE id = ? AND deleted_at IS NOT NULL")
    }

    /// 打开作品，记下打开时间，返回它的引擎。删了的作品要先 `restore`。工程库打不开（坏了、格式不认识、
    /// 开发期的旧工程）时报错带上作品名，不记打开时间，作品照样留在列表里。
    public func open(_ id: String, options: StoreOptions = .init()) throws -> Engine {
        let name = try openableName(id)
        try FileManager.default.createDirectory(atPath: projectDirectory(id), withIntermediateDirectories: true)
        let engine: Engine
        do {
            engine = try Engine.open(projectPath(id), options: options)
        } catch KernelError.corrupt(let message) {
            throw KernelError.corrupt("作品「\(name)」打不开：\(message)")
        }
        try update(id, "UPDATE projects SET opened_at = ? WHERE id = ? AND deleted_at IS NULL", [Store.nowMillis()])
        return engine
    }

    /// 没删的作品的名字；没有这个作品或已删就报不合法。
    private func openableName(_ id: String) throws -> String {
        try locked {
            let s = try db.prepare("SELECT name FROM projects WHERE id = ? AND deleted_at IS NULL AND \(Self.notImporting)")
            defer { s.finalize() }
            try s.bind(1, id)
            guard try s.step() else { throw KernelError.invalid("没有这个作品，或它的状态不允许这样做：\(id)") }
            return s.text(0) ?? ""
        }
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        db.close()
    }

    // MARK: 内部

    /// 改一行：先按顺序绑 `values`（nil 绑成 NULL），最后绑 id。一行都没改到就是没有这个作品
    /// （或状态不对，比如删了的作品不能改名、没删的不能找回）。
    private func update(_ id: String, _ sql: String, _ values: [(any SQLiteValue)?] = []) throws {
        try locked {
            let s = try db.prepare(sql)
            defer { s.finalize() }
            for (k, value) in values.enumerated() {
                if let value { try value.bind(to: s, at: Int32(k + 1)) } else { try s.bindNull(Int32(k + 1)) }
            }
            try s.bind(Int32(values.count + 1), id)
            _ = try s.step()
            guard db.changes == 1 else { throw KernelError.invalid("没有这个作品，或它的状态不允许这样做：\(id)") }
        }
    }

    func transaction(_ body: () throws -> Void) throws {
        try db.exec("BEGIN IMMEDIATE")
        do {
            try body()
            try db.exec("COMMIT")
        } catch {
            try? db.exec("ROLLBACK")
            throw error
        }
    }

    func locked<T>(_ body: () throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { throw KernelError.invalid("作品库已关闭") }
        return try body()
    }

    private static func checkName(_ name: String) throws {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw KernelError.invalid("作品名为空")
        }
    }
}

/// 能绑进 SQLite 语句的值。
protocol SQLiteValue {
    func bind(to s: Statement, at i: Int32) throws
}

extension String: SQLiteValue {
    func bind(to s: Statement, at i: Int32) throws { try s.bind(i, self) }
}

extension Int64: SQLiteValue {
    func bind(to s: Statement, at i: Int32) throws { try s.bind(i, self) }
}
