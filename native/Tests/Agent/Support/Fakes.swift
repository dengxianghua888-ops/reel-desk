// 替身：媒体三类（导入照约定只出命令，由工具层放进草稿）；和一个在读高水位之后插进一条提交的内核入口
// （模拟另一条连接并发编辑）。
import Agent
import Foundation
import Kernel

struct FakeFrames: FrameProvider {
    func frame(_ document: Document, at time: Ticks, maxDimension: Int) async throws -> FrameImage {
        FrameImage(data: Data([0x89, 0x50, 0x4E, 0x47]), mimeType: "image/png", width: maxDimension,
                   height: maxDimension * 9 / 16)
    }
}

/// 同上，另记下每次拿到的文档里有哪些片段（看工具层给的是草稿还是工程）。
final class SeenFrames: FrameProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [[String]] = []

    var clips: [[String]] { lock.withLock { seen } }

    func frame(_ document: Document, at time: Ticks, maxDimension: Int) async throws -> FrameImage {
        record(document.tracks.flatMap { $0.clips.map(\.id) })
        return try await FakeFrames().frame(document, at: time, maxDimension: maxDimension)
    }

    private func record(_ ids: [String]) { lock.withLock { seen.append(ids) } }
}

/// 照应用里的 WorkImporter：这个路径没登记过就先出一条 ImportAsset（1 秒的素材），再出 InsertClip 放整段；
/// 登记过的复用。片段 id 按文档里已有的片段数起，素材 id 按已有的素材数起，避开重复。
struct FakeImporter: AssetImporter {
    func plan(_ request: ImportRequest) async throws -> ImportPlan {
        let doc = request.document
        var commands: [any EditCommand] = []
        let asset: Asset
        if let found = doc.assets.values.first(where: { $0.path == request.path }) {
            asset = found
        } else {
            let media = MediaInfo(duration: second, width: 1920, height: 1080, frameDuration: second / 25,
                                  variableFrameRate: false, codec: "avc1", bitDepth: 8, transfer: "BT.709",
                                  primaries: "BT.709", matrix: "BT.709", rotation: 0, hasAudio: true)
            asset = Asset(id: "ia\(doc.assets.count + 1)", path: request.path, bookmark: Data(), size: 1, modified: 0,
                          fingerprint: "0000000000000000", media: media)
            commands.append(ImportAsset(asset: asset))
        }
        let id = "imp\(doc.clipCount + 1)"
        commands.append(InsertClip(track: request.track, clip: Clip(id: id, asset: asset.id, sourceIn: 0,
                                                                   sourceOut: asset.media.duration, start: request.at)))
        return ImportPlan(commands: commands, clipIDs: [id], note: "时长在后台读")
    }
}

struct FakeExporter: ExportProvider {
    func export(_ request: ExportRequest, actor: String) async throws -> ExportResult {
        ExportResult(path: request.path ?? "/默认/成片.mp4", duration: 1.5, elapsed: 0.25, bytes: 1024)
    }
}

/// 包住 Engine：第一次读 lastSeq 之后、返回之前，以「用户」身份插进一条命令，像别的连接正好在这时提交。
actor RacingEndpoint: CommandEndpoint {
    let engine: Engine
    private var pending: JSONValue?

    init(engine: Engine, interleave: JSONValue) { self.engine = engine; pending = interleave }
    nonisolated var commands: [CommandInfo] { engine.commands }

    var lastSeq: Int64 {
        get async {
            let seq = await engine.lastSeq
            if let p = pending { pending = nil; _ = try? await engine.perform(name: "insert_clip", params: p.data, actor: "user") }
            return seq
        }
    }

    var autoAdopt: Bool { get async { await engine.autoAdopt } }
    func currentState() async -> (document: Document, seq: Int64, basis: String) { await engine.currentState() }
    func entries(after: Int64, limit: Int) async throws -> [JournalEntry] {
        try await engine.entries(after: after, limit: limit)
    }
    // 草稿：原样转给 Engine。
    func performInDraft(name: String, params: Data, actor: String, requestKey: String?) async throws -> DraftReceipt {
        try await engine.performInDraft(name: name, params: params, actor: actor, requestKey: requestKey)
    }
    func performInDraft(_ commands: [(name: String, params: Data)], actor: String, basis: String,
                        request: ToolRequest?) async throws -> DraftReceipt? {
        try await engine.performInDraft(commands, actor: actor, basis: basis, request: request)
    }
    func toolReplay(actor: String, key: String, tool: String, arguments: String) async throws -> DraftReceipt? {
        try await engine.toolReplay(actor: actor, key: key, tool: tool, arguments: arguments)
    }
    func undoInDraft(actor: String, requestKey: String?) async throws -> DraftReceipt? {
        try await engine.undoInDraft(actor: actor, requestKey: requestKey)
    }
    func redoInDraft(actor: String, requestKey: String?) async throws -> DraftReceipt? {
        try await engine.redoInDraft(actor: actor, requestKey: requestKey)
    }
    func openDraft(of actor: String) async -> Int64? { await engine.openDraft(of: actor) }
    func draft(_ id: Int64) async throws -> DraftView? { try await engine.draft(id) }
    func liveDrafts() async -> [DraftView] { await engine.liveDrafts() }
    func propose(actor: String, title: String, requestKey: String?) async throws -> ProposeReceipt {
        try await engine.propose(actor: actor, title: title, requestKey: requestKey)
    }
    func rebaseDraft(_ id: Int64, actor: String) async throws -> [DraftConflict] {
        try await engine.rebaseDraft(id, actor: actor)
    }
    func discardDraft(_ id: Int64?, actor: String, request: ToolRequest?) async throws -> DraftReceipt? {
        try await engine.discardDraft(id, actor: actor, request: request)
    }
    nonisolated func draftChanges() -> AsyncStream<DraftChanges> { engine.draftChanges() }
}

/// 原样转给 Engine；每次调用先交给 `watch` 看一眼：「entries <after>」「draft <id>」「propose <执行者>」
/// 「discard <执行者>」。用来数调用、核对调用那一刻的状态。`failNextPropose` 让下一次提交报错（草稿留着）；
/// `show` 让工程本身读出来是给定的文档（比如去掉画布的老工程）。`beforePerform` 在每次往草稿里加一步之前跑
/// （参数是第几次，从 1 数），用来在这一刻插进别的改动，或者抛错。
final class ProbeEndpoint: ComparisonEndpoint, @unchecked Sendable {
    let engine: Engine
    private let lock = NSLock()
    private var watcher: (@Sendable (String) -> Void)?
    private var proposeFailures = 0
    private var shown: (doc: Document, commits: Int64)?
    private var afterDiscardHook: (@Sendable () async -> Void)?
    private var performHook: (@Sendable (Int) async throws -> Void)?
    private var performs = 0
    private let beforeToolCommit: (@Sendable () async -> Void)?
    private let afterReplayMiss: (@Sendable () async throws -> Void)?

    init(engine: Engine, beforeToolCommit: (@Sendable () async -> Void)? = nil,
         afterReplayMiss: (@Sendable () async throws -> Void)? = nil) {
        self.engine = engine
        self.beforeToolCommit = beforeToolCommit
        self.afterReplayMiss = afterReplayMiss
    }
    /// 每次丢完草稿、返回之前跑一下（比如在这时扫一遍记忆账本）。
    func afterDiscard(_ f: @escaping @Sendable () async -> Void) { lock.withLock { afterDiscardHook = f } }
    func watch(_ f: @escaping @Sendable (String) -> Void) { lock.withLock { watcher = f } }
    func failNextPropose() { lock.withLock { proposeFailures += 1 } }
    func show(_ doc: Document, commits: Int64 = 0) { lock.withLock { shown = (doc, commits) } }
    func beforePerform(_ f: @escaping @Sendable (Int) async throws -> Void) { lock.withLock { performHook = f } }
    private func note(_ call: String) { lock.withLock { watcher }?(call) }

    var commands: [CommandInfo] { engine.commands }
    var lastSeq: Int64 { get async { await engine.lastSeq } }
    var autoAdopt: Bool { get async { await engine.autoAdopt } }
    func currentState() async -> (document: Document, seq: Int64, basis: String) {
        note("currentState")
        let state = await engine.currentState()
        guard let (doc, commits) = lock.withLock({ shown }) else { return state }
        let seq = state.seq + commits
        return (doc, seq, state.basis.dropLast(String(state.seq).count) + String(seq)) // project:<work>:<seq>
    }
    func entries(after: Int64, limit: Int) async throws -> [JournalEntry] {
        note("entries \(after)")
        return try await engine.entries(after: after, limit: limit)
    }
    func performInDraft(name: String, params: Data, actor: String, requestKey: String?) async throws -> DraftReceipt {
        let (n, hook) = lock.withLock { () -> (Int, (@Sendable (Int) async throws -> Void)?) in
            performs += 1
            return (performs, performHook)
        }
        try await hook?(n)
        return try await engine.performInDraft(name: name, params: params, actor: actor, requestKey: requestKey)
    }
    func performInDraft(_ commands: [(name: String, params: Data)], actor: String, basis: String,
                        request: ToolRequest?) async throws -> DraftReceipt? {
        let (n, hook) = lock.withLock { () -> (Int, (@Sendable (Int) async throws -> Void)?) in
            performs += 1
            return (performs, performHook)
        }
        try await hook?(n)
        await beforeToolCommit?()
        return try await engine.performInDraft(commands, actor: actor, basis: basis, request: request)
    }
    func toolReplay(actor: String, key: String, tool: String, arguments: String) async throws -> DraftReceipt? {
        let r = try await engine.toolReplay(actor: actor, key: key, tool: tool, arguments: arguments)
        if r == nil { try await afterReplayMiss?() }
        return r
    }
    func undoInDraft(actor: String, requestKey: String?) async throws -> DraftReceipt? {
        try await engine.undoInDraft(actor: actor, requestKey: requestKey)
    }
    func redoInDraft(actor: String, requestKey: String?) async throws -> DraftReceipt? {
        try await engine.redoInDraft(actor: actor, requestKey: requestKey)
    }
    func openDraft(of actor: String) async -> Int64? { await engine.openDraft(of: actor) }
    func draft(_ id: Int64) async throws -> DraftView? {
        note("draft \(id)")
        return try await engine.draft(id)
    }
    func liveDrafts() async -> [DraftView] {
        note("liveDrafts")
        return await engine.liveDrafts()
    }
    func submitForReview(roundID: String, baselineSeq: Int64, candidates: [(draft: ReviewDraftReference, title: String)],
                         policy: ReviewPolicy) async throws -> ReviewRound {
        try await engine.submitForReview(roundID: roundID, baselineSeq: baselineSeq, candidates: candidates, policy: policy)
    }
    func reviewRound(_ roundID: String) async throws -> ReviewRound? { try await engine.reviewRound(roundID) }
    func propose(actor: String, title: String, requestKey: String?) async throws -> ProposeReceipt {
        note("propose \(actor)")
        let fail = lock.withLock {
            defer { proposeFailures = max(proposeFailures - 1, 0) }
            return proposeFailures > 0
        }
        if fail { throw TestError("提交失败（测试）") }
        return try await engine.propose(actor: actor, title: title, requestKey: requestKey)
    }
    func rebaseDraft(_ id: Int64, actor: String) async throws -> [DraftConflict] { try await engine.rebaseDraft(id, actor: actor) }
    func discardDraft(_ id: Int64?, actor: String, request: ToolRequest?) async throws -> DraftReceipt? {
        note("discard \(actor)")
        await beforeToolCommit?()
        let receipt = try await engine.discardDraft(id, actor: actor, request: request)
        if let f = lock.withLock({ afterDiscardHook }) { await f() }
        return receipt
    }
    func draftChanges() -> AsyncStream<DraftChanges> { engine.draftChanges() }
}

/// 线程安全地记一串字符串。
final class Calls: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    var list: [String] { lock.withLock { items } }
    func add(_ s: String) { lock.withLock { items.append(s) } }
    func reset() { lock.withLock { items.removeAll() } }
}
