// Agent 接口向下要的东西，全在这一个文件里：
// - `CommandEndpoint`：内核给的入口（命令清单、读文档、读日志、草稿）。外接 Agent 改工程只有一条路：
//   命令进执行者自己的草稿，提交成建议，用户采用后才并进工程（STATE 第 21 条），所以这里没有直接改
//   工程的 perform、undo、redo（不变量第 4 条）。改草稿的调用返回时已经落盘（不变量第 5 条）。应用里
//   就是内核的 `Engine`，签名和它的公开方法一样；协议留着是为了写明 Agent 用到 Engine 的哪几样。
// - 三个媒体能力（取画面、导入素材、导出）：媒体线实现，界面线在应用里用 `MediaHooks` 接上。
//   没接上时对应工具回清楚的错误，别的工具照常用。
import Foundation
import Kernel

/// 内核的入口。实现方要保证：一条一条串行执行；改草稿的调用返回时已经落盘；抛错时草稿和工程都没有改动。
public protocol CommandEndpoint: Sendable {
    /// 已登记的命令。每次 tools/list 都重新取。
    var commands: [CommandInfo] { get }
    /// 当前工程的文档、它对应的日志序号和标记（内核 `Engine.projectBasis`，带作品），同一时刻、同一个作品取的
    /// （中间不会插进别的命令）。
    func currentState() async -> (document: Document, seq: Int64, basis: String)
    /// 序号大于 `after` 的最多 `limit` 条日志，按序号升序。
    func entries(after: Int64, limit: Int) async throws -> [JournalEntry]
    /// 日志最后一条的序号，空工程是 0。
    var lastSeq: Int64 { get async }
    /// 工程开没开自动采用（只有用户能开关）。
    var autoAdopt: Bool { get async }

    // 草稿（每个执行者最多一个打开的）。语义见内核 Drafts.swift。改草稿、提交、丢弃都可以带请求键
    // （内核 Requests.swift）：同一个执行者带同一个键再来，不再执行，回上次的结果，标上重发。不带键的写法
    // 在下面的扩展里。
    /// 往执行者的草稿里加一步（没有打开的就以当前日志最后一条为基线新开）；工程不变。
    func performInDraft(name: String, params: Data, actor: String, requestKey: String?) async throws -> DraftReceipt
    /// 按顺序往执行者的草稿里放好几步：全放进去，或者抛错、草稿不变（能重做的步也不变）。`basis` 是调用者读到的
    /// 那份文档的标记（`DraftView.basis` 或 `currentState` 的 basis），和现在的对不上回 nil、什么都不做。
    func performInDraft(_ commands: [(name: String, params: Data)], actor: String, basis: String,
                        request: ToolRequest?) async throws -> DraftReceipt?
    func toolReplay(actor: String, key: String, tool: String, arguments: String) async throws -> DraftReceipt?
    /// 撤销、重做执行者草稿里的一步；没有可撤销、可重做的返回 nil。
    func undoInDraft(actor: String, requestKey: String?) async throws -> DraftReceipt?
    func redoInDraft(actor: String, requestKey: String?) async throws -> DraftReceipt?
    /// 执行者打开着的草稿 id。
    func openDraft(of actor: String) async -> Int64?
    func draft(_ id: Int64) async throws -> DraftView?
    /// 所有打开的和待审的草稿。
    func liveDrafts() async -> [DraftView]
    /// 提交执行者打开的草稿成为待审的建议（开着自动采用就立刻采用）。
    func propose(actor: String, title: String, requestKey: String?) async throws -> ProposeReceipt
    func rebaseDraft(_ id: Int64, actor: String) async throws -> [DraftConflict]
    /// 未指定草稿时用执行者打开的草稿，没有则回 nil。
    @discardableResult
    func discardDraft(_ id: Int64?, actor: String, request: ToolRequest?) async throws -> DraftReceipt?
    /// 草稿事件流（开了、提交、采用、丢弃、过期、rebase），语义见内核 ChangeFeed.swift；作品关了流就结束。
    /// Agent 这边只由 `DraftWatch` 订阅。
    func draftChanges() -> AsyncStream<DraftChanges>
}

/// 不带请求键的写法（和 Engine 上 `requestKey` 默认 nil 一样）。
extension CommandEndpoint {
    public func performInDraft(name: String, params: Data, actor: String) async throws -> DraftReceipt {
        try await performInDraft(name: name, params: params, actor: actor, requestKey: nil)
    }

    public func undoInDraft(actor: String) async throws -> DraftReceipt? { try await undoInDraft(actor: actor, requestKey: nil) }

    public func redoInDraft(actor: String) async throws -> DraftReceipt? { try await redoInDraft(actor: actor, requestKey: nil) }

    public func propose(actor: String, title: String) async throws -> ProposeReceipt {
        try await propose(actor: actor, title: title, requestKey: nil)
    }

    @discardableResult
    public func discardDraft(_ id: Int64, actor: String) async throws -> DraftReceipt? {
        try await discardDraft(id, actor: actor, request: nil)
    }
}

extension Engine: CommandEndpoint {
    public nonisolated var commands: [CommandInfo] { registry.infos }

    /// 在 Engine 的队列上一次取三样，所以是同一时刻的。
    public func currentState() -> (document: Document, seq: Int64, basis: String) { (document(), lastSeq, projectBasis) }
}

/// 比较轮在固定作品的端点上提交；不走普通建议的自动采用路径。
public protocol ComparisonEndpoint: CommandEndpoint {
    func submitForReview(roundID: String, baselineSeq: Int64,
                         candidates: [(draft: ReviewDraftReference, title: String)], policy: ReviewPolicy) async throws -> ReviewRound
    func reviewRound(_ roundID: String) async throws -> ReviewRound?
}

extension Engine: ComparisonEndpoint {}

// MARK: - 媒体能力（媒体线实现，界面线接上）

/// 取画面：文档 `document` 的时间线 `time` 处合成后的一帧，长边缩到不超过 `maxDimension` 像素。文档由工具层给：
/// 默认是调用者的草稿，也可能是工程本身；实现方按传进来的这份合成，不要自己去取当前工程。
public protocol FrameProvider: Sendable {
    func frame(_ document: Document, at time: Ticks, maxDimension: Int) async throws -> FrameImage
}

public struct FrameImage: Sendable, Equatable {
    /// 编码好的图片（PNG 或 JPEG）。
    public var data: Data
    public var mimeType: String
    public var width: Int
    public var height: Int

    public init(data: Data, mimeType: String, width: Int, height: Int) {
        self.data = data
        self.mimeType = mimeType
        self.width = width
        self.height = height
    }
}

/// 导入素材：读素材文件，返回把它登记进工程、放上时间线要执行的命令（通常是 `ImportAsset` 加 `InsertClip`）。
/// 不改工程：命令由 Agent 工具层放进执行者的草稿（外接 Agent 改工程只有这一条路）。原片只读（不变量
/// 第 2 条），不读整个文件（不变量第 1 条）。
///
/// 实现方注意：做 `ImportAsset` 要读原片身份（书签、抽样指纹），这是同步读盘，外接盘还可能卡在授权提示上。
/// 这些放在实现方自己的队列或线程上，读完再恢复 `plan` 的续体；不要在 Swift 并发线程池里同步等。工具层
/// 只 `await` 这个方法，不在池里阻塞。
public protocol AssetImporter: Sendable {
    func plan(_ request: ImportRequest) async throws -> ImportPlan
}

public struct ImportRequest: Sendable, Equatable {
    /// 素材文件的绝对路径。
    public var path: String
    /// 放到哪条轨道、时间线什么位置：工具层已换算成绝对的（不给轨道放 v1，不给位置接在那条轨道末尾）。
    public var track: String
    public var at: Ticks
    /// 草稿此刻的文档（没有草稿时是工程的）：用来避开已有的 id、复用登记过的素材。
    public var document: Document

    public init(path: String, track: String, at: Ticks, document: Document) {
        self.path = path
        self.track = track
        self.at = at
        self.document = document
    }
}

public struct ImportPlan: Sendable {
    /// 按顺序放进草稿的命令，参数都是绝对的。
    public var commands: [any EditCommand]
    /// 放上时间线的新片段。
    public var clipIDs: [String]
    /// 给 Agent 看的一句说明（比如「时长还在后台读」）。
    public var note: String?

    public init(commands: [any EditCommand], clipIDs: [String], note: String? = nil) {
        self.commands = commands
        self.clipIDs = clipIDs
        self.note = note
    }
}

/// 导出成片。不改工程；按下到写完才返回。
public protocol ExportProvider: Sendable {
    func export(_ request: ExportRequest, actor: String) async throws -> ExportResult
}

public struct ExportRequest: Sendable, Equatable {
    /// 成片路径；nil 用应用的默认位置。
    public var path: String?
    /// 预设名；nil 用默认预设。
    public var preset: String?

    public init(path: String? = nil, preset: String? = nil) {
        self.path = path
        self.preset = preset
    }
}

public struct ExportResult: Sendable, Equatable {
    public var path: String
    /// 成片时长，秒。
    public var duration: Double?
    /// 这次导出用了多久，秒。
    public var elapsed: Double?
    public var bytes: Int64?

    public init(path: String, duration: Double? = nil, elapsed: Double? = nil, bytes: Int64? = nil) {
        self.path = path
        self.duration = duration
        self.elapsed = elapsed
        self.bytes = bytes
    }
}

/// 媒体能力（取画面、导入、导出、转写）的挂接点。界面线在应用里随时接上或换掉（线程安全）。
public final class MediaHooks: @unchecked Sendable {
    private let lock = NSLock()
    private var _frames: (any FrameProvider)?
    private var _importer: (any AssetImporter)?
    private var _exporter: (any ExportProvider)?
    private var _transcripts: (any TranscriptProvider)?

    public init(frames: (any FrameProvider)? = nil, importer: (any AssetImporter)? = nil,
                exporter: (any ExportProvider)? = nil, transcripts: (any TranscriptProvider)? = nil) {
        _frames = frames
        _importer = importer
        _exporter = exporter
        _transcripts = transcripts
    }

    public var frames: (any FrameProvider)? {
        get { lock.withLock { _frames } }
        set { lock.withLock { _frames = newValue } }
    }

    public var importer: (any AssetImporter)? {
        get { lock.withLock { _importer } }
        set { lock.withLock { _importer = newValue } }
    }

    public var exporter: (any ExportProvider)? {
        get { lock.withLock { _exporter } }
        set { lock.withLock { _exporter = newValue } }
    }

    /// 转写和文字稿（Transcripts.swift）。
    public var transcripts: (any TranscriptProvider)? {
        get { lock.withLock { _transcripts } }
        set { lock.withLock { _transcripts = newValue } }
    }
}
