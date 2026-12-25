// 工程库：一个 SQLite 文件加一个快照目录。只由 `Engine` 持有，所有改动在 Engine 的队列上串行。
//
// - journal：一条命令一行。序号从 1 起连续；命令名、参数 JSON、执行者、差异 JSON、时间（毫秒）、
//   撤销链 link。
// - meta：格式版本。
// - request：请求键，同一请求重发只执行一次（Requests.swift）。草稿的旁表见 Drafts.swift。
// - 快照不在库里，在旁边的目录（见 Snapshots.swift）。
//
// 保存就是往 journal 追加一行（不变量第 3、5 条）：一条 INSERT 自动提交成一个事务。落盘口径只有一种
// （检查点一定的）：WAL + synchronous=FULL，`append` 返回时这一行已写进 WAL 并 fsync 过。进程被杀、
// 系统崩溃不丢；断电或拔盘时，盘自带写缓存里最后几条可能丢（WAL 每帧带校验和，丢的是整条）。
// 前台连接不做检查点（wal_autocheckpoint=0）；检查点和快照都在后台线程，和前台不共用锁。
//
// 撤销、重做各自也是一条日志：命令名 `undo`、`redo`，参数 `{"of":被弹出的那条}`，差异是被弹出那条
// 差异的反向。两个栈串在日志里：每条的 link 是它压栈时下面那一格（普通命令、重做压进撤销栈，撤销
// 压进重做栈；不能撤销的命令 link 记 -1，不进栈；新的普通命令清空重做栈）。内存和快照里只记两个
// 栈顶，所以重开后照样能撤销，撤销一步只多读一行，和历史多长无关。撤销、重做的参数里还记着原命令名
// （`command`），给界面的栈顶见 StackTops.swift。
import Foundation

public struct StoreOptions: Sendable {
    /// 每隔多少条日志存一份快照。
    public var snapshotEvery: Int
    /// 最多留几份快照。
    public var keepSnapshots: Int
    public var registry: CommandRegistry
    /// 只给测试用：后台快照的文件写好、还没换上时，在快照线程上调用，参数是快照的序号。
    public var snapshotProbe: (@Sendable (Int64) -> Void)?
    /// 草稿的基线之后超过这么多步：打开工程时先自动 rebase，核对冲突时只按重跑（Drafts.swift）。
    public var draftFarBehind: Int64
    /// 一份草稿最多这么多步（Drafts.swift）。常量 `StoreOptions.draftMaxSteps`，只有测试改小。
    public var draftMaxSteps: Int
    /// 格式升级前的留底怎么做（FormatBackup.swift）。只给测试用：换掉克隆、复制，模拟失败。
    var backup = FormatBackup.standard
    /// 只能由作品库的隐藏暂存入口打开，普通工程不接受载入种子。
    var packageImportStage = false
    /// 只给测试用：排队的自动采用每并进一条、看下一条之前，在引擎的队列上调用。
    var autoAdoptProbe: (@Sendable () -> Void)?
    /// 前台占用计数（ForegroundActivity.swift）：开着自动采用时，它大于 0 期间提交的建议先排队。默认是进程里
    /// 那一处，测试各建各的。
    public var foreground: ForegroundActivity
    public static let draftFarBehind: Int64 = 1000
    /// 审阅条的「改了什么」、组队的并排比都跟草稿步数走，所以草稿步数有上限。
    public static let draftMaxSteps = 500

    public init(snapshotEvery: Int = 500, keepSnapshots: Int = 3, registry: CommandRegistry = .standard,
                snapshotProbe: (@Sendable (Int64) -> Void)? = nil, draftFarBehind: Int64 = StoreOptions.draftFarBehind,
                draftMaxSteps: Int = StoreOptions.draftMaxSteps, foreground: ForegroundActivity = .shared) {
        self.foreground = foreground
        self.snapshotEvery = snapshotEvery
        self.keepSnapshots = keepSnapshots
        self.registry = registry
        self.snapshotProbe = snapshotProbe
        self.draftFarBehind = draftFarBehind
        self.draftMaxSteps = draftMaxSteps
    }
}

/// 日志里的一条。「记录」面板和 Agent 的「我刚才做了什么」读的就是它。
public struct JournalEntry: Equatable, Sendable {
    public let seq: Int64
    public let name: String
    public let params: String
    public let actor: String
    public let diff: String
    /// Unix 时间，毫秒。
    public let at: Int64
}

/// 一步已落盘的回执。
public struct Receipt: Sendable, Equatable {
    public let seq: Int64
    /// 这一步的差异，规范 JSON。
    public let diff: String
    /// 带请求键重发、上次已经做过（Requests.swift）：这是上次那一步的回执，这次没再执行。
    public let duplicate: Bool

    public init(seq: Int64, diff: String, duplicate: Bool = false) {
        self.seq = seq
        self.diff = diff
        self.duplicate = duplicate
    }
}

public enum ReplayMode: Sendable {
    /// 重放日志里存的差异（打开工程用这个）。
    case diff
    /// 用登记表重新执行命令（撤销重做按被弹出那条重算反向差异），并核对产出的差异和日志里存的一致。
    case command
}

/// 打开时从哪里起步。
public struct LoadInfo: Equatable, Sendable {
    /// 用的快照到第几条为止；0 表示没用快照，从空文档起。
    public let snapshotSeq: Int64
    /// 快照之后重放了几条。
    public let replayed: Int
    /// 日志最后一条的序号。
    public let lastSeq: Int64

    public init(snapshotSeq: Int64, replayed: Int, lastSeq: Int64) {
        self.snapshotSeq = snapshotSeq
        self.replayed = replayed
        self.lastSeq = lastSeq
    }
}

/// 撤销栈和重做栈的栈顶，日志序号；0 表示空。
struct History: Codable, Equatable, Sendable {
    var undo: Int64 = 0
    var redo: Int64 = 0
}

final class Store {
    let path: String
    let options: StoreOptions
    private(set) var document: Document
    private(set) var lastSeq: Int64
    private(set) var history: History
    /// 撤销底线（UndoFloor.swift）：定底线那条日志的序号，没有为 0。打开时从 meta 读一行，不靠重放。
    private(set) var undoFloor: Int64
    /// 撤销、重做栈顶（StackTops.swift）。
    let tops: StackTops
    /// 变更流的订阅者（ChangeFeed.swift）：每条日志落盘后发一次。
    let feed = ChangeFeed()
    /// 草稿事件的订阅者（同上）：草稿状态落盘后由 Drafts 发。
    let draftFeed = Feed<DraftChanges> { $0.merged(with: $1) }
    let loadInfo: LoadInfo

    /// 草稿旁表（Drafts.swift）和日志用同一个连接、同一条串行队列。
    let db: Connection
    private let insert: Statement
    private let lookup: Statement
    /// 请求键（Requests.swift），和日志同一个连接。
    let requests: RequestLog
    private let snapshots: SnapshotWriter
    private var broken = false
    private var closed = false

    /// 不能撤销的命令在 link 里记这个。
    static let notUndoable: Int64 = -1

    /// 打开工程库；文件不存在就新建。
    static func open(_ path: String, options: StoreOptions) throws -> Store {
        guard options.snapshotEvery >= 1, options.keepSnapshots >= 1 else {
            throw KernelError.invalid("snapshotEvery 和 keepSnapshots 至少为 1")
        }
        let db = try Connection(path: path)
        try configure(db)
        let dir = SnapshotFile.directory(for: path)
        try ensureSchema(db) { oldFormat in
            // 要升格式的旧库先只读地重放一遍：打不开的（比如开发期没登记素材的工程）在这里就报错，
            // 库一个字节不改，不升级、不写日志。能打开的先留底再升级，留底没成也不升级。
            _ = try load(db, dir: dir, mode: .diff, useSnapshot: true, registry: options.registry)
            try options.backup.save(path, oldFormat: oldFormat)
        }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let (state, info) = try load(db, dir: dir, mode: .diff, useSnapshot: true, registry: options.registry)
        // 序号超过日志最后一条的快照来自断电丢掉的日志尾巴，留着会被以后同序号的新日志误用。
        for seq in SnapshotFile.list(dir) where seq > info.lastSeq { unlink(SnapshotFile.path(dir, seq)) }
        let snapshots = try SnapshotWriter(dbPath: path, keep: options.keepSnapshots, probe: options.snapshotProbe)
        return try Store(path: path, options: options, db: db, state: state, info: info, snapshots: snapshots)
    }

    private init(path: String, options: StoreOptions, db: Connection, state: SnapshotState, info: LoadInfo,
                 snapshots: SnapshotWriter) throws {
        self.path = path
        self.options = options
        self.db = db
        document = state.document
        history = state.history
        lastSeq = info.lastSeq
        loadInfo = info
        self.snapshots = snapshots
        insert = try db.prepare(
            "INSERT INTO journal(seq, name, params, actor, diff, at, link) VALUES (?, ?, ?, ?, ?, ?, ?)")
        lookup = try Self.prepareLookup(db)
        requests = try RequestLog(db: db)
        tops = try StackTops(db: db, registry: options.registry, history: state.history)
        undoFloor = Int64(try db.scalar("SELECT value FROM meta WHERE key = 'undo_floor'") ?? "") ?? 0
    }

    deinit { close() }

    // MARK: 追加

    /// 执行一条命令并落盘；返回时这一条已经 fsync。命令不合法时抛 `.invalid`，文档和库都不变。
    /// 带请求键时这个键和这一条同一个事务落盘；见过这个键就回上次的回执，不再执行（Requests.swift）。
    func append(_ command: some EditCommand, actor: String, requestKey: String? = nil) throws -> Receipt {
        try perform(command, actor: actor, requestKey: requestKey)
    }

    /// 按命令名和参数 JSON 追加（Agent 接口走这个）。参数会按规范格式重新编码后入库。
    func append(name: String, params: Data, actor: String, requestKey: String? = nil) throws -> Receipt {
        try perform(options.registry.decode(name: name, params: params), actor: actor, requestKey: requestKey)
    }

    /// 内核自己用（采用建议、开关自动采用）：这条日志和 `alongside` 对旁表、meta 的改动在同一个事务里落盘。
    func append(_ command: any EditCommand, actor: String,
                alongside: @escaping (Connection, Int64) throws -> Void) throws -> Receipt {
        try perform(command, params: CanonicalJSON.string(command), actor: actor, alongside: alongside)
    }

    private func perform(_ command: any EditCommand, actor: String, requestKey: String?) throws -> Receipt {
        let params = try CanonicalJSON.string(command)
        try checkWritable(actor)
        let mark = try RequestLog.Mark(actor: actor, key: requestKey, .journal, type(of: command).name, params: params)
        if let seq = try requests.seen(mark)?.seq { return try requests.receipt(seq, duplicate: true) }
        return try perform(command, params: params, actor: actor, alongside: requests.alongside(mark))
    }

    private func perform(_ command: any EditCommand, params: String, actor: String,
                         alongside: ((Connection, Int64) throws -> Void)? = nil) throws -> Receipt {
        try checkWritable(actor)
        let kind = type(of: command)
        if kind.name == RestoreProjectState.name {
            guard command is RestoreProjectState, options.packageImportStage, actor == LegacyImport.actor, lastSeq == 0,
                  try db.scalar("SELECT 1 FROM draft LIMIT 1") == nil else {
                throw KernelError.invalid("载入工程状态仅允许导入执行者在空暂存工程中执行")
            }
        }
        // 先改内存里的文档；命令不合法会在这里抛错，此时文档没改、库里什么都没写。
        let diff = try command.apply(to: &document)
        let seq = lastSeq + 1
        let receipt = try commit(name: kind.name, params: params, actor: actor, diff: diff,
                                 link: kind.undoable ? history.undo : Self.notUndoable,
                                 history: kind.undoable ? History(undo: seq, redo: 0) : history, alongside: alongside)
        if kind.undoable { tops.performed(seq: seq, command: kind.name) }
        return receipt
    }

    /// 撤销一步；没得撤返回 nil。请求键同 `append`。
    func undo(actor: String, requestKey: String? = nil) throws -> Receipt? {
        try reverse(undo: true, actor: actor, requestKey: requestKey)
    }

    /// 重做一步；没得重做返回 nil。
    func redo(actor: String, requestKey: String? = nil) throws -> Receipt? {
        try reverse(undo: false, actor: actor, requestKey: requestKey)
    }

    /// 从一个栈弹出一格、套用它的反向差异，把这一步压进另一个栈。
    private func reverse(undo: Bool, actor: String, requestKey: String?) throws -> Receipt? {
        try checkWritable(actor)
        let mark = try RequestLog.Mark(actor: actor, key: requestKey, .journal, undo ? "undo" : "redo")
        if let seen = try requests.seen(mark) { return try seen.seq.map { try requests.receipt($0, duplicate: true) } }
        let top = undo ? history.undo : history.redo
        // 撤销栈顶在底线上或底线以下：和没得撤一样（底线以下的步都比底线那条序号小）。
        guard top != 0, !undo || top > undoFloor,
              let current = try (undo ? tops.undo : tops.redo) ?? tops.top(top) else {
            try requests.note(mark)  // 回 nil 也记：重发照样回 nil
            return nil
        }
        let popped = try Self.row(lookup, top)
        // 弹出之后另一边的新栈顶，先算好（查库失败时还什么都没写）。
        let below = try tops.top(popped.link)
        let diff = popped.diff.inverted()
        do { try diff.apply(to: &document) } catch {
            // 反向差异套不上说明文档和日志已经不一致，不能带着继续写。
            broken = true
            throw error
        }
        let seq = lastSeq + 1
        let receipt = try commit(name: undo ? "undo" : "redo",
                                 params: CanonicalJSON.string(ReverseParams(of: top, command: current.command)),
                                 actor: actor, diff: diff, link: undo ? history.redo : history.undo,
                                 history: undo ? History(undo: popped.link, redo: seq)
                                     : History(undo: seq, redo: popped.link), alongside: requests.alongside(mark))
        tops.reversed(undo: undo, seq: seq, current: current, below: below)
        return receipt
    }

    /// 定撤销底线（UndoFloor.swift）：一条 set_undo_floor 日志，和 meta 里的 undo_floor 同一个事务落盘；
    /// 重做栈清空。只有 user 和 import 能定。
    func setUndoFloor(_ command: SetUndoFloor, actor: String) throws -> Receipt {
        try checkWritable(actor)
        guard SetUndoFloor.actors.contains(actor) else {
            throw KernelError.invalid("撤销底线只有用户和导入能定，\(actor) 不能")
        }
        let diff = try command.apply(to: &document)
        let receipt = try commit(name: SetUndoFloor.name, params: CanonicalJSON.string(command), actor: actor,
                                 diff: diff, link: Self.notUndoable, history: History(undo: history.undo, redo: 0)) { db, seq in
            let s = try db.prepare("INSERT OR REPLACE INTO meta(key, value) VALUES ('undo_floor', ?)")
            defer { s.finalize() }
            try s.bind(1, String(seq))
            _ = try s.step()
        }
        undoFloor = receipt.seq
        tops.clearRedo()
        return receipt
    }

    /// 把已经改进文档的一步写进日志。写失败时把文档改回去再抛错。
    private func commit(name: String, params: String, actor: String, diff: Diff, link: Int64,
                        history next: History, alongside: ((Connection, Int64) throws -> Void)? = nil) throws -> Receipt {
        let seq = lastSeq + 1
        let at = Self.nowMillis()
        // 牵动的转场窗口要看改前的文档：就地反着套回去再套上，每次提交只算这一次，跟着变更发出去。套不上说明文档已经
        // 不可信（不该发生），什么都没写。
        let windows: TransitionReach
        do { windows = try document.transitionReach(after: diff) } catch {
            broken = true
            throw error
        }
        let diffText: String
        do {
            diffText = try CanonicalJSON.string(diff)
            if alongside != nil { try db.exec("BEGIN IMMEDIATE") }
            insert.reset()
            try insert.bind(1, seq)
            try insert.bind(2, name)
            try insert.bind(3, params)
            try insert.bind(4, actor)
            try insert.bind(5, diffText)
            try insert.bind(6, at)
            try insert.bind(7, link)
            // 自动提交：一条 INSERT 就是一个事务。走完这一步，这一行已写进 WAL 并 fsync。
            _ = try insert.step()
            insert.reset()
            // 有旁表要一起改时，这一行和旁表的改动在同一个事务里，一起落盘或都不落。
            if let alongside {
                try alongside(db, seq)
                try db.exec("COMMIT")
            }
        } catch {
            insert.reset()
            if alongside != nil { try? db.exec("ROLLBACK") }
            // 没落盘：把内存里的文档改回去。改不回去就要求重新打开，绝不带着错的文档继续。
            do { try diff.inverted().apply(to: &document) } catch { broken = true }
            throw error
        }
        lastSeq = seq
        history = next
        feed.publish(EngineChange(first: seq, seq: seq, command: name, actor: actor, range: diff.timeRange(with: windows),
                                  windows: windows))
        if seq % Int64(options.snapshotEvery) == 0 {
            let entry = SnapshotFile.entryFingerprint(name: name, params: params, diff: diffText, at: at)
            snapshots.submit(seq: seq, entry: entry, state: SnapshotState(document: document, history: history))
        }
        return Receipt(seq: seq, diff: diffText)
    }

    func checkWritable(_ actor: String) throws {
        try checkUsable()
        guard !actor.isEmpty else { throw KernelError.invalid("执行者为空") }
    }

    func checkUsable() throws {
        guard !closed else { throw KernelError.invalid("工程库已关闭") }
        guard !broken else { throw KernelError.needsReopen }
    }

    // MARK: 读日志

    /// 序号大于 `after` 的最多 `limit` 条，按序号升序。
    func entries(after: Int64, limit: Int) throws -> [JournalEntry] {
        guard !closed else { throw KernelError.invalid("工程库已关闭") }
        let s = try db.prepare(
            "SELECT seq, name, params, actor, diff, at FROM journal WHERE seq > ? ORDER BY seq LIMIT ?")
        defer { s.finalize() }
        try s.bind(1, after)
        try s.bind(2, Int64(limit))
        var out: [JournalEntry] = []
        while try s.step() {
            out.append(JournalEntry(seq: s.int64(0), name: s.text(1) ?? "", params: s.text(2) ?? "",
                                    actor: s.text(3) ?? "", diff: s.text(4) ?? "", at: s.int64(5)))
        }
        return out
    }

    // MARK: 快照和关闭

    /// 等后台快照全部写完。返回最近一次快照失败的原因（没有失败就是 nil）。
    /// 快照失败不丢数据：日志里什么都在，只是下次打开要多重放几条。
    func waitForSnapshots() -> String? {
        snapshots.drain()
        return snapshots.lastError
    }

    /// 工程包发布前预热缓存。可重建，耐久性由日志和撤销底线保证。
    func snapshotCurrent() throws {
        let row = try Self.row(lookup, lastSeq)
        let entry = SnapshotFile.entryFingerprint(name: row.name, params: row.params, diff: row.diffText, at: row.at)
        snapshots.submit(seq: lastSeq, entry: entry, state: SnapshotState(document: document, history: history))
        if let error = waitForSnapshots() { throw KernelError.io(error) }
    }

    func close() {
        guard !closed else { return }
        closed = true
        feed.finish()
        draftFeed.finish()
        snapshots.close()
        insert.finalize()
        lookup.finalize()
        requests.finalize()
        tops.finalize()
        db.close()
    }

    // MARK: 打开和重放（重放本身在 StoreReplay.swift）

    /// 只读地重建文档，不保留连接。测试和诊断用：可以选重放方式、要不要用快照。
    static func load(_ path: String, mode: ReplayMode, useSnapshot: Bool,
                     registry: CommandRegistry) throws -> (SnapshotState, LoadInfo) {
        let db = try Connection(path: path)
        defer { db.close() }
        try configure(db)
        try checkFormat(db, allowUpgradable: true)
        return try load(db, dir: SnapshotFile.directory(for: path), mode: mode, useSnapshot: useSnapshot,
                        registry: registry)
    }

    static func nowMillis() -> Int64 { Int64((Date().timeIntervalSince1970 * 1000).rounded()) }
}
