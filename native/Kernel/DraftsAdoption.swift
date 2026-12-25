import Foundation

extension Drafts {
    /// 普通采用和选版共用同一个请求身份。回执先于草稿状态核对，重开后照样可重发。
    func adopt(_ id: Int64, actor: String, requestKey: String?, roundID: String? = nil) throws -> DraftOutcome {
        try Self.userOnly(actor, "采用建议")
        let mark = try RequestLog.Mark(actor: actor, key: requestKey, .draft, AdoptDraft.name, params: String(id))
        return try adoptNow(id, actor: actor, manualMark: mark, expectedRoundID: roundID)
    }

    /// 当场自动采用时，proposeMark 把先前的提交回执补成采用（或冲突）。人工采用失败可用原键重试。
    func adoptNow(_ id: Int64, actor: String, _ proposeMark: RequestLog.Mark? = nil,
                  manualMark: RequestLog.Mark? = nil, expectedRoundID: String? = nil) throws -> DraftOutcome {
        try store.checkWritable(actor)
        let round = try reviewRoundID(for: id).map { key in
            guard let record = try reviewRound(key) else { throw KernelError.corrupt("草稿所属审阅轮已丢失") }
            return record
        }
        if let expectedRoundID, round?.roundID != expectedRoundID { throw KernelError.invalid("草稿不属于这轮审阅") }
        if round != nil, actor != "user" { throw KernelError.invalid("审阅轮只能由用户选版") }
        if let seq = try store.requests.seen(manualMark)?.seq {
            return .adopted(draft: id, receipt: try store.requests.receipt(seq, duplicate: true))
        }
        guard let d = live[id], d.status == .pending else {
            throw KernelError.invalid("草稿 \(id) 不是待审的建议，不能采用")
        }
        if let round {
            guard round.state == .pending, d.baseline == round.baselineSeq,
                  d.document != nil, d.conflicts.isEmpty else {
                throw KernelError.invalid("这轮审阅已结束或工程已改，请重新生成")
            }
        }
        let conflicts = try check(id).conflicts
        guard conflicts.isEmpty else {
            try markStale(id, conflicts, actor, proposeMark)
            return .conflicts(draft: id, conflicts)
        }
        let siblings = round?.draftIDs.filter { $0 != id } ?? []
        let command = AdoptDraft(draft: id, author: d.actor, baseline: d.baseline, title: d.title,
                                 steps: d.steps.map(\.command))
        let receipt = try store.append(command, actor: actor) { db, seq in
            try self.closeDraft(id, status: .adopted, actor: actor, seq: seq)
            for sibling in siblings { try self.closeDraft(sibling, status: .discarded, actor: actor) }
            if let round {
                try self.run("UPDATE review_round SET state = 'chosen', chosen_draft = ? WHERE id = ? AND state = 'pending'",
                             [.int(id), .text(round.roundID)])
                guard db.changes == 1 else { throw KernelError.invalid("这轮审阅已结束") }
            }
            try self.store.requests.note(manualMark ?? proposeMark, seq: seq, draft: id)
        }
        forgetClosedDraft(id, status: .adopted, actor: actor)
        for sibling in siblings { forgetClosedDraft(sibling, status: .discarded, actor: actor) }
        return .adopted(draft: id, receipt: receipt)
    }

    /// 和调用方的日志及回执一起落盘。
    func closeDraft(_ id: Int64, status: DraftStatus, actor: String, seq: Int64 = 0) throws {
        try run("UPDATE draft SET status = ?, seq = ?, conflicts = NULL, closed_by = ? "
                + "WHERE id = ? AND status IN ('open', 'pending')",
                [.text(status.rawValue), .int(seq), .text(actor), .int(id)])
        guard store.db.changes == 1 else { throw KernelError.invalid("草稿 \(id) 已关闭") }
        try run("DELETE FROM draft_step WHERE draft = ?", [.int(id)])
    }

    /// 提交成功后才更新内存和发事件。
    func forgetClosedDraft(_ id: Int64, status: DraftStatus, actor: String) {
        live[id] = nil
        announce(id, status == .adopted ? .adopted : .discarded, status, actor)
    }
}
