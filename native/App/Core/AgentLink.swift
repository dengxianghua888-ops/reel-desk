// Agent 接口在应用里的落脚（不碰媒体框架，快测里能测）：
// - `WorkEndpoint`：转发器。Agent 的调用转给当前打开的作品的 Engine（命令进 Agent 自己的草稿，提交、采用
//   后才进工程）；没打开作品时回清楚的错误，不崩。换作品时只换目标：在途的调用拿的是开始时的那个 Engine，
//   照常做完。
// - `WorkImporter`：import_media 的计划。复用界面导入的路（身份在素材的门上读，拼 `ImportAsset`），再加一条
//   `InsertClip`；只出计划，由 Agent 工具层放进草稿。
// 取画面、导出要媒体框架，在 UI/AgentMedia.swift。
import Agent
import Foundation
import Kernel

/// 没打开作品时，Agent 的命令类工具回这个。
struct NoWorkOpen: LocalizedError {
    var errorDescription: String? { UIText.agentNoWork }
}

final class WorkEndpoint: CommandEndpoint, @unchecked Sendable {
    /// 当前打开的作品。
    struct Target: Sendable {
        let id: String
        var name: String
        let engine: Engine
    }

    private let lock = NSLock()
    private var target: Target?
    private var review: DraftReview?

    init() {}

    /// 打开作品时接上，回首页时传 nil。
    @discardableResult
    func attach(_ t: Target?) -> DraftReview? {
        let (old, next) = lock.withLock {
            let old = review
            if target?.engine !== t?.engine { review = t.map { DraftReview($0.engine) } }
            target = t
            return (old, review)
        }
        if old !== next { old?.stop() }
        return next
    }

    func draftReview() throws -> DraftReview {
        guard let review = lock.withLock({ review }) else { throw NoWorkOpen() }
        return review
    }

    func rename(_ id: String, to name: String) {
        lock.withLock { if target?.id == id { target?.name = name } }
    }

    /// 当前作品；没打开就抛「先在剪辑 Agent 里打开一个作品」。
    func current() throws -> Target {
        guard let t = lock.withLock({ target }) else { throw NoWorkOpen() }
        return t
    }

    // MARK: CommandEndpoint（每样转一行）

    /// 命令清单和作品无关：没打开作品时 tools/list 照样完整。
    var commands: [CommandInfo] { CommandRegistry.standard.infos }

    /// 没打开作品时给空工程（这个接口不能报错）；read_project 的回答里 seq 为 0，basis 为空（删词不认）。
    func currentState() async -> (document: Document, seq: Int64, basis: String) {
        guard let t = try? current() else { return (Document(), 0, "") }
        return await t.engine.currentState()
    }

    func entries(after: Int64, limit: Int) async throws -> [JournalEntry] {
        try await current().engine.entries(after: after, limit: limit)
    }

    var lastSeq: Int64 {
        get async { await (try? current())?.engine.lastSeq ?? 0 }
    }

    var autoAdopt: Bool { get async { await (try? current())?.engine.autoAdopt ?? false } }

    func performInDraft(name: String, params: Data, actor: String, requestKey: String?) async throws -> DraftReceipt {
        try await current().engine.performInDraft(name: name, params: params, actor: actor, requestKey: requestKey)
    }

    func performInDraft(_ commands: [(name: String, params: Data)], actor: String, basis: String,
                        request: ToolRequest?) async throws -> DraftReceipt? {
        try await current().engine.performInDraft(commands, actor: actor, basis: basis, request: request)
    }

    func toolReplay(actor: String, key: String, tool: String, arguments: String) async throws -> DraftReceipt? {
        try await current().engine.toolReplay(actor: actor, key: key, tool: tool, arguments: arguments)
    }

    func undoInDraft(actor: String, requestKey: String?) async throws -> DraftReceipt? {
        try await current().engine.undoInDraft(actor: actor, requestKey: requestKey)
    }

    func redoInDraft(actor: String, requestKey: String?) async throws -> DraftReceipt? {
        try await current().engine.redoInDraft(actor: actor, requestKey: requestKey)
    }

    func openDraft(of actor: String) async -> Int64? { await (try? current())?.engine.openDraft(of: actor) }

    func draft(_ id: Int64) async throws -> DraftView? { try await current().engine.draft(id) }

    func liveDrafts() async -> [DraftView] { await (try? current())?.engine.liveDrafts() ?? [] }

    /// 工程开着自动采用时提交就并进工程（前台占着就排队，空下来再并）。界面跟着内核的变更流刷新，这里不管。
    func propose(actor: String, title: String, requestKey: String?) async throws -> ProposeReceipt {
        try await current().engine.propose(actor: actor, title: title, requestKey: requestKey)
    }

    func rebaseDraft(_ id: Int64, actor: String) async throws -> [DraftConflict] {
        try await current().engine.rebaseDraft(id, actor: actor)
    }

    func discardDraft(_ id: Int64?, actor: String, request: ToolRequest?) async throws -> DraftReceipt? {
        try await current().engine.discardDraft(id, actor: actor, request: request)
    }

    func draftChanges() -> AsyncStream<DraftChanges> { (try? current())?.engine.draftChanges() ?? AsyncStream { $0.finish() } }
}

/// Agent 的 import_media：读素材、出计划（登记过的素材复用，再放一个片段到工具层算好的轨道和位置）。
final class WorkImporter: AssetImporter {
    private let endpoint: WorkEndpoint
    private let gate: FileGate
    private let probe: MediaImport.Probe

    init(endpoint: WorkEndpoint, gate: FileGate, probe: @escaping MediaImport.Probe) {
        self.endpoint = endpoint
        self.gate = gate
        self.probe = probe
    }

    func plan(_ request: ImportRequest) async throws -> ImportPlan {
        _ = try endpoint.current() // 没打开作品就别读原片了，直接说清楚
        let (asset, register) = try await MediaImport.plan(URL(fileURLWithPath: request.path), in: request.document,
                                                           gate: gate, probe: probe)
        let clip = Clip(id: UUID().uuidString.lowercased(), asset: asset.id, sourceIn: 0,
                        sourceOut: asset.media.duration, start: request.at)
        let commands: [any EditCommand] = (register.map { [$0] } ?? []) + [InsertClip(track: request.track, clip: clip)]
        return ImportPlan(commands: commands, clipIDs: [clip.id])
    }
}
