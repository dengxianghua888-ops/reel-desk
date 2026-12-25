// 往草稿里加步（草稿的流程见 Drafts.swift）：一次加一步的 `perform`，和一次放好几步的 `perform(_:actor:basis:)`。
//
// 草稿的文档只在新开（和重开工程）时从工程复制一次，之后每步都在 `live[id]` 里就地改：命令不合法时文档不变；
// 落盘失败时按反向差异改回去。
//
// 一次放好几步（按词删，Agent/TranscriptTools.swift）：
// - 放之前核对调用者读到的那份文档还是不是现在这份：`basis`（`DraftView.basis`，没有打开的草稿时
//   `Engine.projectBasis`，都带作品）对不上回 nil，什么都不做。核对和放进去之间插不进别的调用（`Engine` 是 actor，
//   这一段同步做完），同一个执行者从另一条连接同时改草稿、应用里中途换了作品，都不会让这一批落在别的文档上。
// - 要么全放进去，要么草稿不变：有一步不合法、超过步数上限、落盘失败，文档按已做各步的反向差异改回去，步骤和
//   能重做的步都不动。全放进去以后能重做的步清空，和加一步一样。
// - 各步照旧一步一行 draft_step（撤销一次退一步），在一个事务里落盘（一次 fsync）。
import Foundation

extension Drafts {
    /// 往执行者打开的草稿里加一步；没有就以当前日志最后一条为基线新开。命令不合法时什么都不写。
    func perform(name: String, params: Data, actor: String, requestKey: String? = nil) throws -> DraftReceipt {
        try store.checkWritable(actor)
        let command = try store.options.registry.decode(name: name, params: params)
        let mark = try RequestLog.Mark(actor: actor, key: requestKey, .draft, type(of: command).name,
                                       params: try CanonicalJSON.string(command))
        if let seen = try store.requests.seen(mark), let r = try replayed(seen) { return r }
        return try put([command], actor: actor, mark: mark)
    }

    /// 按顺序把 `commands` 放进执行者的草稿。`basis` 和执行者现在的那份文档对不上回 nil，什么都不做；有一步放不进去
    /// 就抛错，草稿不变。回执是最后一步的。
    func perform(_ commands: [(name: String, params: Data)], actor: String, basis: String,
                 request: ToolRequest?) throws -> DraftReceipt? {
        let mark = try request?.mark(actor: actor)
        if let r = try toolReplay(mark) { return r }
        try store.checkWritable(actor)
        guard !commands.isEmpty else { throw KernelError.invalid("一步都没有") }
        let decoded = try commands.map { try store.options.registry.decode(name: $0.name, params: $0.params) }
        if let id = openID(of: actor) {
            let steps = live[id]!.steps.map { (name: $0.name, params: $0.params) }
            guard Draft.basis(work: work, id, live[id]!.baseline, steps) == basis else { return nil }
        } else {
            guard projectBasis == basis else { return nil }
        }
        return try put(decoded, actor: actor, mark: mark, extra: request?.extra)
    }

    /// 把各步按顺序套到执行者打开的草稿上（没有就以当前日志最后一条为基线新开），一个事务落盘。出错时文档改回去、
    /// 新开的草稿不留，步骤和能重做的步不动。`commands` 不空；回执是最后一步的。
    private func put(_ commands: [any EditCommand], actor: String, mark: RequestLog.Mark?,
                     extra: String? = nil) throws -> DraftReceipt {
        for c in commands where !type(of: c).undoable {
            throw KernelError.invalid("\(type(of: c).name) 不能撤销，不能放进草稿")
        }
        let existing = openID(of: actor)
        let before = existing.map { live[$0]!.steps.count } ?? 0
        guard before + commands.count <= store.options.draftMaxSteps else { throw KernelError.draftFull(steps: before) }
        let id = existing ?? nextID
        if existing == nil {
            live[id] = Draft(id: id, actor: actor, baseline: store.lastSeq, status: .open, title: "",
                             document: store.document)
        }
        var applied: [Diff] = [], steps: [Draft.Step] = []
        let r: DraftReceipt
        do {
            try editable(id)
            for c in commands {
                let diff = try c.apply(to: &live[id]!.document!)
                applied.append(diff)
                steps.append(Draft.Step(command: c, name: type(of: c).name, params: try CanonicalJSON.string(c),
                                        diff: diff, diffText: try CanonicalJSON.string(diff)))
            }
            r = receipt(id, steps: before + steps.count, diff: steps[steps.count - 1].diffText, extra: extra)
            try write {
                if existing == nil {
                    try run("INSERT INTO draft(id, actor, baseline, status, title, seq, at) VALUES (?, ?, ?, 'open', '', 0, ?)",
                            [.int(id), .text(actor), .int(live[id]!.baseline), .int(Store.nowMillis())])
                }
                for (k, step) in steps.enumerated() { try insert(step, n: before + k + 1, into: id) }
                try store.requests.note(mark, draft: id, receipt: r.stored())
            }
        } catch {
            if existing == nil {
                live[id] = nil
            } else {
                for diff in applied.reversed() { try? diff.inverted().apply(to: &live[id]!.document!) }
            }
            throw error
        }
        if existing == nil { nextID += 1 }
        live[id]!.steps += steps
        live[id]!.undone = []
        if existing == nil { announce(id, .opened, .open, actor) }
        return r
    }
}

extension Drafts {
    /// 没有打开的草稿时，工程本身此刻的标记（`Engine.projectBasis`）。
    var projectBasis: String { "project:\(work):\(store.lastSeq)" }
}

extension Draft {
    /// 草稿文档的标记（`DraftView.basis`）：同一个作品、同一份草稿、同一个基线、各步命令名和参数一样，文档就一样。
    static func basis(work: String, _ id: Int64, _ baseline: Int64, _ steps: [(name: String, params: String)]) -> String {
        var h = FNV1a()
        for step in steps {
            h.mix(step.name)
            h.mix(step.params)
        }
        return "draft:\(work):\(id):\(baseline):\(steps.count):" + h.hex
    }
}

extension DraftView {
    /// 这份草稿文档的标记：`draft:作品:id:基线:步数:各步命令名和参数的摘要`（撤一步再做一步，步数一样摘要也变；
    /// 每次读都一样，重启应用也一样）。步数最多 500，花费有上限。改之前原样交回 `performInDraft(_:actor:basis:)`。
    public var basis: String { Draft.basis(work: work, id, baseline, steps.map { (name: $0.name, params: $0.params) }) }
}

/// FNV-1a 64 位摘要：每次算都一样，重启应用也一样。每段之后再乘一次作分隔（异或 0）。
struct FNV1a {
    private var h: UInt64 = 0xcbf2_9ce4_8422_2325

    mutating func mix(_ s: String) {
        for byte in s.utf8 { h = (h ^ UInt64(byte)) &* 0x0000_0100_0000_01b3 }
        h = h &* 0x0000_0100_0000_01b3
    }

    var hex: String { String(h, radix: 16) }
}
