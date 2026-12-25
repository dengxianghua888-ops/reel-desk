// 编辑会话：Agent 的命令先进草稿，提交后成为一条建议，用户采用时整组并进工程（推进计划第 94 行，
// STATE 第 21 条）。
//
// - 草稿 = 从基线（分出时日志的最后一条）分出的文档副本加有序的步骤。每步照旧经登记表解码、套到副本上
//   得差异。步骤存在同一个库的旁表 draft、draft_step 里，每次改动一个事务、一次 fsync，落盘后才回执
//   （不变量第 5 条）。草稿不进 journal：日志只记工程真改了什么，放弃的草稿不让重放变长（第 1 条）。
// - 每个执行者最多一个打开的草稿；提交（propose）后成为待审的建议，再发命令就开新草稿。
// - 一份草稿最多 `StoreOptions.draftMaxSteps`（常量 500）步：审阅条的「改了什么」、组队的并排比都跟步数走。
//   到了上限再发命令就报错，草稿不变；撤销一步能再放一步，交上去以后再发命令开新的。
// - 采用是一条普通日志 `adopt_draft`（DraftModel.swift），和旁表的状态在同一个事务里写；撤销照旧弹一格。
// - 冲突：在当前文档上重跑各步，报错或差异和草稿里的不一样；碰了别人在基线之后改过的片段、素材；别人在
//   草稿碰到的位置之前平移过时间线。三条的并集，有就拒绝采用、标过期，不做部分采用。基线之后超过
//   `StoreOptions.draftFarBehind`（常量 1000）步时只按重跑核对，读日志的量不随它涨。
// - 重开工程：基线之后不超过这个步数的草稿，按这些步的反向差异把当前文档退回基线再套草稿各步；
//   超过的先自动 rebase 一次（只按重跑核对），有冲突就标过期。
// - 「自动采用」是工程级设置，值在 meta 里，改它是一条日志（`set_auto_adopt`），Agent 改不了。开着时提交
//   建议后立刻采用，执行者记 `auto:<起草的执行者>`；有冲突照样拒绝。前台占着（你在播放、拖动、导出）时先
//   排队，空下来按提交顺序采用（ForegroundActivity.swift）；关掉自动采用时，排着的留下待审。
// - 改草稿、提交、丢弃可以带请求键（Requests.swift）：键和那一步在同一个 `write` 里落盘，重发回上次的回执。
// - 开了、提交、采用、丢弃、过期、rebase 都在旁表写盘以后发一条草稿事件（`Engine.draftChanges()`）；写盘失败
//   不发。打开工程时恢复、自动 rebase 那时还没有订阅者，不发。
import Foundation

final class Drafts {
    /// 一次最多报这么多处冲突。
    static let maxConflicts = 20

    let store: Store
    /// 这个作品的标记：工程库路径的摘要（`DraftView.work`），放进 basis，换了作品就对不上。
    let work: String
    /// 基线之后超过这么多步：打开工程时先自动 rebase；核对冲突时只按重跑，不再逐条读日志。
    /// 常量 `StoreOptions.draftFarBehind`（1000），只有测试改小。
    var farBehind: Int64 { store.options.draftFarBehind }
    /// 打开的和待审的草稿。打开工程时由 `load`（DraftsRestore.swift）恢复。
    var live: [Int64: Draft] = [:]
    var nextID: Int64
    private(set) var autoAdopt: Bool
    /// 等前台空下来再自动采用的建议，按提交顺序。只在内存里。
    private(set) var queued: [Int64] = []

    init(store: Store) throws {
        self.store = store
        var h = FNV1a()
        h.mix(store.path)
        work = h.hex
        autoAdopt = try store.db.scalar("SELECT value FROM meta WHERE key = 'auto_adopt'") == "1"
        nextID = (Int64(try store.db.scalar("SELECT IFNULL(MAX(id), 0) FROM draft") ?? "0") ?? 0) + 1
        try load()
    }

    /// 执行者打开着的草稿 id。只返回 id：草稿的文档留在 `live` 里就地改，别处不拿副本（拿着就会触发写时复制）。
    func openID(of actor: String) -> Int64? {
        live.first { $0.value.actor == actor && $0.value.status == .open }?.key
    }

    func liveViews() -> [DraftView] { live.values.sorted { $0.id < $1.id }.map { $0.view(work: work) } }

    func view(_ id: Int64) throws -> DraftView? {
        if let d = live[id] { return d.view(work: work) }
        let q = try store.db.prepare("SELECT actor, baseline, status, title, seq, closed_by FROM draft WHERE id = ?")
        defer { q.finalize() }
        try q.bind(1, id)
        guard try q.step() else { return nil }
        return DraftView(id: id, actor: q.text(0) ?? "", baseline: q.int64(1),
                         status: DraftStatus(rawValue: q.text(2) ?? "") ?? .discarded, title: q.text(3) ?? "",
                         adoptedSeq: q.int64(4), steps: [], conflicts: [], document: nil, closedBy: q.text(5), work: work)
    }

    // MARK: 起草（往草稿里加步在 DraftSteps.swift）

    /// 撤销草稿里的最后一步；没有打开的草稿或草稿是空的时返回 nil。
    func undo(actor: String, requestKey: String? = nil) throws -> DraftReceipt? {
        try store.checkWritable(actor)
        let mark = try RequestLog.Mark(actor: actor, key: requestKey, .draft, "undo")
        if let seen = try store.requests.seen(mark) { return try replayed(seen) }
        guard let id = openID(of: actor), let step = live[id]!.steps.last else {
            try store.requests.note(mark)  // 回 nil 也记：重发照样回 nil
            return nil
        }
        try editable(id)
        let inverse = step.diff.inverted()
        let r = receipt(id, steps: live[id]!.steps.count - 1, diff: try CanonicalJSON.string(inverse))
        try inverse.apply(to: &live[id]!.document!)
        do {
            try write {
                try run("DELETE FROM draft_step WHERE draft = ? AND n = ?", [.int(id), .int(Int64(live[id]!.steps.count))])
                try store.requests.note(mark, draft: id, receipt: r.stored())
            }
        } catch {
            try? step.diff.apply(to: &live[id]!.document!)
            throw error
        }
        live[id]!.steps.removeLast()
        live[id]!.undone.append(step)
        return r
    }

    /// 重做草稿里刚撤销的一步；没有可重做的返回 nil。
    func redo(actor: String, requestKey: String? = nil) throws -> DraftReceipt? {
        try store.checkWritable(actor)
        let mark = try RequestLog.Mark(actor: actor, key: requestKey, .draft, "redo")
        if let seen = try store.requests.seen(mark) { return try replayed(seen) }
        guard let id = openID(of: actor), let step = live[id]!.undone.last else {
            try store.requests.note(mark)
            return nil
        }
        try editable(id)
        let r = receipt(id, steps: live[id]!.steps.count + 1, diff: step.diffText)
        try step.diff.apply(to: &live[id]!.document!)
        do {
            try write {
                try insert(step, n: live[id]!.steps.count + 1, into: id)
                try store.requests.note(mark, draft: id, receipt: r.stored())
            }
        } catch {
            try? step.diff.inverted().apply(to: &live[id]!.document!)
            throw error
        }
        live[id]!.undone.removeLast()
        live[id]!.steps.append(step)
        return r
    }

    /// 打开着的草稿 `id` 改完以后有 `steps` 步时的回执。
    func receipt(_ id: Int64, steps: Int, diff: String, extra: String? = nil) -> DraftReceipt {
        DraftReceipt(draft: id, steps: steps, baseline: live[id]!.baseline, diff: diff, duplicate: false,
                     draftStatus: .open, extra: extra)
    }

    /// 请求键见过：上次改草稿的回执，带上草稿现在的状态。
    func replayed(_ seen: RequestLog.Seen) throws -> DraftReceipt? {
        try DraftReceipt.replayed(seen) { try status($0) }
    }

    func toolReplay(_ mark: RequestLog.Mark?) throws -> DraftReceipt? {
        guard let seen = try store.requests.seen(mark) else { return nil }
        if let r = try replayed(seen) { return r }
        // 旧版丢弃只存草稿号，原来的工具结果也只用这个号。
        guard let id = seen.draft, let draft = try view(id) else { throw KernelError.corrupt("请求键缺少工具回执") }
        return try discardedReceipt(id, baseline: draft.baseline, duplicate: true)
    }

    /// 草稿现在的状态：打开的、待审的在内存里，关掉的查库（主键）。
    private func status(_ id: Int64) throws -> DraftStatus {
        if let d = live[id] { return d.status }
        return try view(id)?.status ?? .discarded
    }

    /// 过期（有冲突）或文档没恢复出来的草稿不能再改，要先 rebase 或丢弃。
    func editable(_ id: Int64) throws {
        let d = live[id]!
        guard d.conflicts.isEmpty, d.document != nil else {
            throw KernelError.invalid("草稿 \(id) 过期了（\(d.conflicts.first?.reason ?? "打开工程时恢复不了")）：先 rebase 或丢弃")
        }
    }

    // MARK: 提交、采用、rebase、丢弃

    /// 提交执行者打开的草稿，成为待审的建议；开着自动采用就立刻采用。有冲突时不提交，草稿标过期。
    /// 带请求键重发回上次的结果（Requests.swift）：待审只记草稿号，当场采用的记那条日志的序号，冲突的存冲突。
    func propose(actor: String, title: String, requestKey: String? = nil) throws -> ProposeReceipt {
        try store.checkWritable(actor)
        let mark = try RequestLog.Mark(actor: actor, key: requestKey, .draft, "propose",
                                       params: CanonicalJSON.string(["title": title]))
        if let seen = try store.requests.seen(mark), let id = seen.draft {
            let outcome: DraftOutcome
            if let seq = seen.seq {
                outcome = .adopted(draft: id, receipt: try store.requests.receipt(seq, duplicate: false))
            } else if let text = seen.receipt {
                outcome = .conflicts(draft: id, try JSONDecoder().decode([DraftConflict].self, from: Data(text.utf8)))
            } else {
                outcome = .pending(draft: id)
            }
            return ProposeReceipt(outcome: outcome, duplicate: true, draftStatus: try status(id))
        }
        let (id, outcome) = try proposeNow(actor: actor, title: title, mark)
        return ProposeReceipt(outcome: outcome, duplicate: false, draftStatus: try status(id))
    }

    private func proposeNow(actor: String, title: String, _ mark: RequestLog.Mark?) throws -> (Int64, DraftOutcome) {
        guard let id = openID(of: actor) else { throw KernelError.invalid("没有打开的草稿：先发命令再提交") }
        guard !live[id]!.steps.isEmpty else { throw KernelError.invalid("草稿 \(id) 是空的，没什么可提交") }
        var conflicts = live[id]!.conflicts
        if conflicts.isEmpty { conflicts = try check(id).conflicts }
        guard conflicts.isEmpty else {
            try markStale(id, conflicts, actor, mark)
            return (id, .conflicts(draft: id, conflicts))
        }
        try write {
            try run("UPDATE draft SET status = 'pending', title = ? WHERE id = ?", [.text(title), .int(id)])
            try store.requests.note(mark, draft: id)
        }
        live[id]!.status = .pending
        live[id]!.title = title
        live[id]!.undone = []
        announce(id, .proposed, .pending, actor)
        guard autoAdopt else { return (id, .pending(draft: id)) }
        // 前台占着，或前面还有排着的（顺序不能乱）：排到队尾，引擎一轮采用一条。
        guard queued.isEmpty, store.options.foreground.count == 0 else {
            queued.append(id)
            return (id, .pending(draft: id))
        }
        return (id, try adoptNow(id, actor: "auto:" + live[id]!.actor, mark))
    }

    /// 采用排在最前面的一条，返回它的结果；用户已经自己采用或丢弃了的跳过，没有了返回 nil。抛错时它留在队里。
    func adoptNextQueued() throws -> DraftOutcome? {
        while autoAdopt, let id = queued.first {
            guard let d = live[id], d.status == .pending else {
                queued.removeFirst()
                continue
            }
            let outcome = try adoptNow(id, actor: "auto:" + d.actor)
            queued.removeFirst()
            return outcome
        }
        return nil
    }

    /// 把草稿挪到当前日志最后一条上：没冲突时基线前移、草稿文档换成「当前工程加各步」；有冲突就标过期。
    func rebase(_ id: Int64, actor: String) throws -> [DraftConflict] {
        try store.checkWritable(actor)
        try ownedOrUser(id, actor)
        guard try reviewRoundID(for: id) == nil else {
            throw KernelError.invalid("审阅轮的基线不能移动，请重新生成")
        }
        let (conflicts, doc) = try check(id)
        guard conflicts.isEmpty else {
            try markStale(id, conflicts, actor)
            return conflicts
        }
        guard let doc else { return [] }  // 基线没动，草稿就是在当前工程上做的
        let last = store.lastSeq
        try write { try run("UPDATE draft SET baseline = ?, conflicts = NULL WHERE id = ?", [.int(last), .int(id)]) }
        live[id]!.baseline = last
        live[id]!.conflicts = []
        live[id]!.document = doc
        live[id]!.undone = []
        announce(id, .rebased, live[id]!.status, actor)
        return []
    }

    /// 丢弃一份打开的或待审的草稿（审阅条上「采用前撤回」也是这个）。工程和日志都不动；记下是谁丢的
    /// （closed_by：用户丢的，还是 Agent 冲突后自己重来丢的）。查重和选择默认草稿在同一次调用做。
    func discard(_ target: Int64?, actor: String, request: ToolRequest?) throws -> DraftReceipt? {
        let mark = try request?.mark(actor: actor)
        if let r = try toolReplay(mark) { return r }
        try store.checkWritable(actor)
        guard let id = target ?? openID(of: actor) else { return nil }
        try ownedOrUser(id, actor)
        let r = try discardedReceipt(id, baseline: live[id]!.baseline, duplicate: false)
        let roundID = try reviewRoundID(for: id)
        try write {
            try closeDraft(id, status: .discarded, actor: actor)
            if let roundID {
                try run("UPDATE review_round SET state = 'cancelled' WHERE id = ? AND state = 'pending'",
                        [.text(roundID)])
            }
            try store.requests.note(mark, draft: id, receipt: r.stored())
        }
        forgetClosedDraft(id, status: .discarded, actor: actor)
        return r
    }

    private func discardedReceipt(_ id: Int64, baseline: Int64, duplicate: Bool) throws -> DraftReceipt {
        DraftReceipt(draft: id, steps: 0, baseline: baseline, diff: try CanonicalJSON.string(Diff()),
                     duplicate: duplicate, draftStatus: .discarded, extra: nil)
    }

    /// 开关自动采用。只有用户能改：Agent（agent:）和自动采用本身（auto:）改不了。
    func setAutoAdopt(_ on: Bool, actor: String) throws -> Receipt {
        try Self.userOnly(actor, "开关自动采用")
        let receipt = try store.append(SetAutoAdopt(on: on), actor: actor) { _, _ in
            try self.run("INSERT OR REPLACE INTO meta(key, value) VALUES ('auto_adopt', ?)", [.text(on ? "1" : "0")])
        }
        autoAdopt = on
        if !on { queued = [] }
        return receipt
    }

    /// 采用和开关自动采用只有用户能做：Agent（agent:）不能，外面也不能冒充自动采用（auto:）。
    static func userOnly(_ actor: String, _ what: String) throws {
        guard !actor.hasPrefix("agent:"), !actor.hasPrefix("auto:") else {
            throw KernelError.invalid("\(what)只有用户能在界面上做")
        }
    }

    /// rebase、丢弃：Agent 只能动自己的草稿，用户都能动。
    private func ownedOrUser(_ id: Int64, _ actor: String) throws {
        guard let d = live[id] else { throw KernelError.invalid("草稿 \(id) 已经采用或丢弃了") }
        guard !actor.hasPrefix("agent:") || d.actor == actor else {
            throw KernelError.invalid("草稿 \(id) 是 \(d.actor) 的，\(actor) 不能动")
        }
    }

    // MARK: 冲突

    /// 核对草稿能不能并进当前工程。基线没动时不用核对（返回的文档为 nil）；动了就在工程的一份副本上重跑
    /// 各步（补充 A），基线之后不超过 farBehind 步时再查 a、b，返回冲突和「当前工程加各步」的文档。
    func check(_ id: Int64) throws -> (conflicts: [DraftConflict], document: Document?) {
        let d = live[id]!
        if d.unreadable { return (d.conflicts, nil) }
        let behind = store.lastSeq - d.baseline
        guard behind > 0 else { return ([], nil) }
        var doc = store.document
        var out: [DraftConflict] = []
        if let c = DraftCheck.rerun(d.steps, on: &doc) { out.append(c) }
        if let mine = d.document, let c = DraftCheck.relinked(d.steps, draft: mine, current: store.document) {
            out.append(c)
        }
        if behind <= farBehind {
            out += try DraftCheck.overlap(d.steps, others: store.entries(after: d.baseline, limit: Int(behind)),
                                          limit: Self.maxConflicts - out.count)
        }
        return (out, doc)
    }

    func markStale(_ id: Int64, _ conflicts: [DraftConflict], _ actor: String,
                           _ mark: RequestLog.Mark? = nil) throws {
        let text = try CanonicalJSON.string(conflicts)
        try write {
            try run("UPDATE draft SET conflicts = ? WHERE id = ?", [.text(text), .int(id)])
            try store.requests.note(mark, draft: id, receipt: text)
        }
        live[id]!.conflicts = conflicts
        announce(id, .stale, live[id]!.status, actor)
    }

    /// 草稿状态已经落盘：发一条事件，带上这一刻主线日志最后一条的序号。
    func announce(_ id: Int64, _ kind: DraftChange.Kind, _ status: DraftStatus, _ actor: String) {
        let change = DraftChange(draft: id, kind: kind, status: status, actor: actor, seq: store.lastSeq)
        store.draftFeed.publish(DraftChanges(events: [change]))
    }

}

// MARK: - 引擎上的接口

extension Engine {
    /// 工程开着「自动采用」吗。
    public var autoAdopt: Bool { drafts.autoAdopt }

    /// 开关自动采用（工程级设置，记一条日志）。只有用户能改，执行者带 `agent:`、`auto:` 的会被拒绝。
    public func setAutoAdopt(_ on: Bool, actor: String) throws -> Receipt { try drafts.setAutoAdopt(on, actor: actor) }

    /// 执行者打开着的草稿 id；没有为 nil。
    public func openDraft(of actor: String) -> Int64? { drafts.openID(of: actor) }

    /// 按命令名和参数 JSON 往执行者的草稿里加一步（没有打开的草稿就新开）。返回时已落盘；工程不变。
    /// `requestKey`：请求键（Requests.swift），同一个执行者带同一个键再来，回上次的回执（`duplicate`），不再执行。
    /// 撤销、重做、提交、丢弃的请求键同此。
    public func performInDraft(name: String, params: Data, actor: String,
                               requestKey: String? = nil) throws -> DraftReceipt {
        try drafts.perform(name: name, params: params, actor: actor, requestKey: requestKey)
    }

    /// 按顺序往执行者的草稿里放好几步，全放进去或者草稿不变（DraftSteps.swift）。`basis` 是调用者读到的那份文档的
    /// 标记（`DraftView.basis`，没有打开的草稿时 `projectBasis`），和现在的对不上回 nil、什么都不做。
    public func performInDraft(_ commands: [(name: String, params: Data)], actor: String,
                               basis: String, request: ToolRequest? = nil) throws -> DraftReceipt? {
        try drafts.perform(commands, actor: actor, basis: basis, request: request)
    }

    /// 算工具计划前按主键读回执，什么都不写。
    public func toolReplay(actor: String, key: String, tool: String, arguments: String) throws -> DraftReceipt? {
        try drafts.toolReplay(ToolRequest(key: key, tool: tool, arguments: arguments).mark(actor: actor))
    }

    /// 工程本身此刻的标记：`project:作品:日志序号`。和 `document()`、`lastSeq` 在同一次调用里取才对得上。
    public var projectBasis: String { drafts.projectBasis }

    public func undoInDraft(actor: String, requestKey: String? = nil) throws -> DraftReceipt? {
        try drafts.undo(actor: actor, requestKey: requestKey)
    }

    public func redoInDraft(actor: String, requestKey: String? = nil) throws -> DraftReceipt? {
        try drafts.redo(actor: actor, requestKey: requestKey)
    }

    /// 一份草稿的现状；没有这个 id 为 nil。
    public func draft(_ id: Int64) throws -> DraftView? { try drafts.view(id) }

    /// 打开的和待审的草稿，按 id。审阅条读这个。
    public func liveDrafts() -> [DraftView] { drafts.liveViews() }

    /// 提交执行者打开的草稿，成为待审的建议。开着自动采用时立刻采用；前台占着就先排队（回 `.pending`，
    /// `autoAdoptQueue` 里有它），空下来再采用。
    public func propose(actor: String, title: String, requestKey: String? = nil) throws -> ProposeReceipt {
        defer { scheduleAutoAdopts() }
        return try drafts.propose(actor: actor, title: title, requestKey: requestKey)
    }

    /// 采用一条待审的建议。`actor` 是做决定的一方，用户点的就是 `user`。
    public func adoptDraft(_ id: Int64, actor: String, requestKey: String? = nil) throws -> DraftOutcome {
        try drafts.adopt(id, actor: actor, requestKey: requestKey)
    }

    public func rebaseDraft(_ id: Int64, actor: String) throws -> [DraftConflict] {
        try drafts.rebase(id, actor: actor)
    }

    /// 丢弃一份草稿。未指定时用执行者打开的草稿，没有则回 nil。
    @discardableResult
    public func discardDraft(_ id: Int64?, actor: String, request: ToolRequest? = nil) throws -> DraftReceipt? {
        try drafts.discard(id, actor: actor, request: request)
    }
}
