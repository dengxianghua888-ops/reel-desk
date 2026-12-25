// 打开工程时恢复草稿（从 Drafts.swift 拆出来）：读旁表里打开的和待审的草稿和它们的步骤；基线之后不超过
// `farBehind` 步的，把当前文档退回基线再套各步；超过的先按重跑自动 rebase，有冲突就标过期。
import Foundation

extension Drafts {
    /// 打开工程时（`init`）调一次。
    func load() throws {
        var drafts: [Draft] = []
        let q = try store.db.prepare(
            "SELECT id, actor, baseline, status, title, conflicts FROM draft WHERE status IN ('open', 'pending') ORDER BY id")
        defer { q.finalize() }
        while try q.step() {
            var d = Draft(id: q.int64(0), actor: q.text(1) ?? "", baseline: q.int64(2),
                          status: DraftStatus(rawValue: q.text(3) ?? "") ?? .open, title: q.text(4) ?? "")
            if !q.isNull(5) { d.conflicts = (try? JSONDecoder().decode([DraftConflict].self, from: q.data(5))) ?? [] }
            drafts.append(d)
        }
        let s = try store.db.prepare("SELECT name, params, diff FROM draft_step WHERE draft = ? ORDER BY n")
        defer { s.finalize() }
        for i in drafts.indices {
            s.reset()
            try s.bind(1, drafts[i].id)
            do {
                while try s.step() {
                    let name = s.text(0) ?? "", params = s.data(1), diffText = s.text(2) ?? ""
                    drafts[i].steps.append(Draft.Step(
                        command: try store.options.registry.decode(name: name, params: params), name: name,
                        params: String(decoding: params, as: UTF8.self),
                        diff: try JSONDecoder().decode(Diff.self, from: Data(diffText.utf8)), diffText: diffText))
                }
            } catch {
                drafts[i].unreadable = true
                drafts[i].conflicts = [Self.unrecoverable("这份草稿的步骤读不出来：\(error)")]
            }
        }
        try restore(drafts.filter { store.lastSeq - $0.baseline <= farBehind })
        for var d in drafts where store.lastSeq - d.baseline > farBehind {
            if try reviewRoundID(for: d.id) != nil {
                d.conflicts = [Self.unrecoverable("工程已改，请重新生成这轮审阅")]
                live[d.id] = d
            } else {
                try rebaseOnOpen(&d)
            }
        }
    }

    /// 近的草稿：按基线从高到低，把当前文档逐条退回各自的基线，再套草稿各步。只读一遍日志。
    private func restore(_ near: [Draft]) throws {
        let ordered = near.sorted { $0.baseline > $1.baseline }
        guard let lowest = ordered.last?.baseline else { return }
        let entries = try store.entries(after: lowest, limit: Int(store.lastSeq - lowest))
        var doc = store.document
        var i = entries.count
        var failure: Error?
        for var d in ordered {
            do {
                if let failure { throw failure }
                while i > 0, entries[i - 1].seq > d.baseline {
                    i -= 1
                    try JSONDecoder().decode(Diff.self, from: Data(entries[i].diff.utf8)).inverted().apply(to: &doc)
                }
            } catch {
                failure = error  // 退回的那份文档已经不可信，后面的都不再用它
            }
            if failure == nil, !d.unreadable {
                var mine = doc
                do {
                    for step in d.steps { try step.diff.apply(to: &mine) }
                    d.document = mine
                } catch {
                    d.conflicts = [Self.unrecoverable("套草稿各步时对不上：\(error)")]
                }
            } else if let failure {
                d.conflicts = [Self.unrecoverable("退回基线时对不上：\(failure)")]
            }
            live[d.id] = d
        }
    }

    /// 远的草稿：只按重跑核对（补充 A），过了就把基线挪到当前，没过就标过期。已经过期的不动。
    private func rebaseOnOpen(_ d: inout Draft) throws {
        if d.conflicts.isEmpty, !d.unreadable {
            var doc = store.document
            if let c = DraftCheck.rerun(d.steps, on: &doc) {
                d.conflicts = [c]
            } else {
                d.baseline = store.lastSeq
                d.document = doc
            }
            var conflicts = Arg.null
            if !d.conflicts.isEmpty { conflicts = .text(try CanonicalJSON.string(d.conflicts)) }
            try write { try run("UPDATE draft SET baseline = ?, conflicts = ? WHERE id = ?", [.int(d.baseline), conflicts, .int(d.id)]) }
        }
        live[d.id] = d
    }

    /// 草稿本身恢复不了（不是和别人冲突）：第 0 步。
    private static func unrecoverable(_ reason: String) -> DraftConflict {
        DraftConflict(step: 0, command: "", target: "", seq: 0, actor: "", reason: reason)
    }
}
