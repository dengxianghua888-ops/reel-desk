// 引擎：一个打开着的工程。界面、外接 Agent、应用内助手、方法改工程都经过它（不变量第 4 条）。
//
// - 它是唯一持有 `Store` 的地方。所有调用排进它自己的串行队列（自定义执行器，不绑主线程，也不占
//   Swift 并发的公共线程池去等 fsync），一个接一个执行，回执序号就是执行顺序。
// - `perform` 返回时这一步已经落盘（WAL + fsync）。快照和检查点在后台，不挡下一步。
// - 撤销、重做用反向差异，各自也是一条日志（见 Store.swift 文件头）。
import Foundation

public actor Engine {
    private let store: Store
    private let queue: DispatchSerialQueue
    public nonisolated let path: String
    public nonisolated let registry: CommandRegistry
    /// 打开时用了哪份快照、重放了几条。
    public nonisolated let loadInfo: LoadInfo
    /// 编辑会话的草稿（Drafts.swift），和工程共用这个库和这条队列。
    let drafts: Drafts
    /// 前台占用计数（ForegroundActivity.swift）。界面拿令牌、渲染缓存和 Agent 看它让路，都用这一个。
    public nonisolated let foreground: ForegroundActivity
    /// 在等前台空下来、好采用排队建议的任务；没在等为 nil。
    var autoAdoptWaiter: Task<Void, Never>?
    let autoAdoptProbe: (@Sendable () -> Void)?
    private nonisolated let feed: ChangeFeed
    private nonisolated let draftFeed: Feed<DraftChanges>

    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    /// 打开工程库；文件不存在就新建。
    public static func open(_ path: String, options: StoreOptions = .init()) throws -> Engine {
        try Engine(path: path, options: options)
    }

    private init(path: String, options: StoreOptions) throws {
        store = try Store.open(path, options: options)
        drafts = try Drafts(store: store)
        queue = DispatchSerialQueue(label: "editing-agent.kernel.engine", qos: .userInitiated)
        self.path = path
        registry = options.registry
        loadInfo = store.loadInfo
        foreground = options.foreground
        autoAdoptProbe = options.autoAdoptProbe
        feed = store.feed
        draftFeed = store.draftFeed
    }

    /// 变更流（ChangeFeed.swift）：主线每提交一条日志发一个值，草稿里的改动不发。每调一次多一个订阅者；
    /// 订阅者慢时只留最新一条（中间的并进去），内存不涨；流退出时自动注销，关工程时结束。
    public nonisolated func changes() -> AsyncStream<EngineChange> { feed.subscribe() }

    /// 草稿事件流（ChangeFeed.swift）：开了、提交成建议、采用、丢弃、过期、rebase，各发一次，草稿状态落盘以后
    /// 才发。订阅者跟得上时每次一条；慢了，同一个草稿只留最新的，最多 `DraftChanges.limit` 条，再多标上
    /// `missed`（重读 `liveDrafts()`）。关工程时结束。
    public nonisolated func draftChanges() -> AsyncStream<DraftChanges> { draftFeed.subscribe() }

    /// 现在有几个变更流的订阅者（测试核对注销用）。
    nonisolated var changeSubscribers: Int { feed.count }

    /// 按命令名和参数 JSON 执行一条命令（Agent 接口走这个）。返回时已落盘。
    /// `requestKey`：请求键（Requests.swift）。同一个执行者带同一个键再来，不再执行，回上次的回执（`duplicate`
    /// 为 true）；同一个键换了命令或参数抛 `.invalid`。撤销、重做的请求键同此。
    public func perform(name: String, params: Data, actor: String, requestKey: String? = nil) throws -> Receipt {
        try store.append(name: name, params: params, actor: actor, requestKey: requestKey)
    }

    /// 执行一条命令。返回时已落盘。命令不合法时抛 `KernelError.invalid`，什么都没写。
    public func perform(_ command: some EditCommand, actor: String, requestKey: String? = nil) throws -> Receipt {
        try store.append(command, actor: actor, requestKey: requestKey)
    }

    /// 当前文档（值类型，拿到的是这一刻的副本，和内核共用存储）。只看一眼就放掉；要拿着跑很久的（导出、后台渲染），
    /// 马上 `detached()` 再放掉这份，不然内核下一次编辑要整份复制。
    public func document() -> Document { store.document }

    /// 日志最后一条的序号。
    public var lastSeq: Int64 { store.lastSeq }

    /// 读取一次已提交的编辑结果。默认取当前提交；请求较早的序号时，在只读连接上重放到该点。
    public func portableSnapshot(at seq: Int64? = nil) async throws -> PortableProjectSnapshot {
        try store.checkUsable()
        let target = seq ?? store.lastSeq
        guard (0...store.lastSeq).contains(target) else {
            throw KernelError.invalid("工程快照序号 \(target) 未提交")
        }
        if target == store.lastSeq {
            let committed = store.document
            return try await ProjectPackage.offQueue {
                PortableProjectSnapshot(sourceSeq: target, state: PortableProjectState(committed))
            }
        }
        return try await ProjectPackage.offQueue { [path, registry] in
            let db = try Connection(path: path, readOnly: true)
            defer { db.close() }
            try db.exec("BEGIN")
            let (state, _) = try Store.load(db, dir: SnapshotFile.directory(for: path), mode: .diff, useSnapshot: true,
                                            registry: registry, through: target)
            return PortableProjectSnapshot(sourceSeq: target, state: PortableProjectState(state.document))
        }
    }

    func snapshotPackageStage() throws { try store.snapshotCurrent() }

    /// 撤销栈不空，并且栈顶在撤销底线之上（UndoFloor.swift；没有底线时底线是 0）。
    public var canUndo: Bool { store.history.undo > store.undoFloor }

    public var canRedo: Bool { store.history.redo != 0 }

    /// 撤销栈顶：撤销一步会反转哪条日志、那一步是什么（「撤销：分割片段」）；没得撤、撤到底线都为 nil。不查库。
    public var undoTop: StackTop? { canUndo ? store.tops.undo : nil }

    /// 重做栈顶；没得重做为 nil。不查库。
    public var redoTop: StackTop? { store.tops.redo }

    /// 算栈顶时读过几行日志（测试核对「重开后只读一行」用）。
    var stackTopReads: Int { store.tops.reads }

    /// 序号大于 `after` 的最多 `limit` 条，按序号升序。
    public func entries(after: Int64, limit: Int) throws -> [JournalEntry] {
        try store.entries(after: after, limit: limit)
    }

    /// 撤销一步；没得撤、撤到底线都返回 nil（带键时也记下，重发照样回 nil）。
    public func undo(actor: String, requestKey: String? = nil) throws -> Receipt? {
        try store.undo(actor: actor, requestKey: requestKey)
    }

    /// 定撤销底线（UndoFloor.swift）：之前的步不能再撤，重做栈清空。`reason` 是给人看的一句话（「导入旧作品「名字」」），
    /// 界面撤到底时从 `undoFloorReason()` 读。执行者只能是 user 或 import。返回时已落盘。
    public func setUndoFloor(reason: String, actor: String) throws -> Receipt {
        try store.setUndoFloor(SetUndoFloor(reason: reason), actor: actor)
    }

    /// 撤销底线：定底线那条日志的序号；没有为 0。
    public var undoFloor: Int64 { store.undoFloor }

    /// 撤到底线了：底线以下还有步，但不能再撤。界面靠它把「没得撤」换成底线的那句话。
    public var atUndoFloor: Bool { store.undoFloor > 0 && store.history.undo <= store.undoFloor }

    /// 底线那条日志的 reason（按序号读一行）；没有底线为 nil。
    public func undoFloorReason() throws -> String? {
        let floor = store.undoFloor
        guard floor > 0, let entry = try store.entries(after: floor - 1, limit: 1).first else { return nil }
        return try JSONDecoder().decode(SetUndoFloor.self, from: Data(entry.params.utf8)).reason
    }

    /// 重做一步；没得重做返回 nil。
    public func redo(actor: String, requestKey: String? = nil) throws -> Receipt? {
        try store.redo(actor: actor, requestKey: requestKey)
    }

    /// 等后台快照全部写完，返回最近一次快照失败的原因（没有就是 nil）。测试和关作品前用。
    public func waitForSnapshots() -> String? { store.waitForSnapshots() }

    /// 关闭：不再等前台空下来（排着队的建议留着待审），等后台快照写完、做一次检查点、关库。之后再调用会抛错。
    public func close() {
        autoAdoptWaiter?.cancel()
        autoAdoptWaiter = nil
        store.close()
    }

    /// 只读地重建一个工程库的文档，不打开引擎。测试和诊断用：可以选重放方式、要不要用快照。
    public static func rebuild(_ path: String, mode: ReplayMode = .diff, useSnapshot: Bool = true,
                               registry: CommandRegistry = .standard) throws -> (Document, LoadInfo) {
        let (state, info) = try Store.load(path, mode: mode, useSnapshot: useSnapshot, registry: registry)
        return (state.document, info)
    }
}
