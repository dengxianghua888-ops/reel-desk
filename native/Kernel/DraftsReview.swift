import Foundation

/// 草稿号只在一个作品里唯一。审阅入口要同时核对作品。
public struct ReviewDraftReference: Equatable, Sendable {
    public let work: String
    public let id: Int64
}

extension DraftView {
    public var reviewReference: ReviewDraftReference { ReviewDraftReference(work: work, id: id) }
}

public enum ReviewPolicy: Sendable {
    case compareThree
    case manualOnly
}

public struct ReviewRound: Equatable, Sendable {
    public enum State: String, Sendable {
        case pending
        case chosen
        case cancelled
        /// 待审时主线已前进。用当前序号计算，读取时不写库。
        case stale
    }

    public let roundID: String
    public let baselineSeq: Int64
    /// 保持提交时的候选顺序，草稿关闭后仍可查询。
    public let draftIDs: [Int64]
    public let state: State
    public let chosenDraftID: Int64?
}

extension Drafts {
    static func createReviewTables(_ db: Connection) throws {
        try db.exec("""
            CREATE TABLE review_round(
              id TEXT PRIMARY KEY, baseline INTEGER NOT NULL, state TEXT NOT NULL, chosen_draft INTEGER
            ) WITHOUT ROWID;
            CREATE INDEX review_round_pending ON review_round(id) WHERE state = 'pending';
            CREATE TABLE review_round_member(
              draft_id INTEGER PRIMARY KEY, round_id TEXT NOT NULL, position INTEGER NOT NULL,
              UNIQUE(round_id, position)
            );
            """)
    }

    func submitForReview(roundID: String, baselineSeq: Int64, candidates: [(draft: ReviewDraftReference, title: String)],
                         policy: ReviewPolicy) throws -> ReviewRound {
        try store.checkWritable("user")
        let ids = candidates.map(\.draft.id)
        guard !roundID.isEmpty, !roundID.utf8.contains(0), ids.count == (policy == .compareThree ? 3 : 1), Set(ids).count == ids.count else {
            throw KernelError.invalid("审阅轮号或候选数量不对")
        }
        guard candidates.allSatisfy({ $0.draft.work == work }) else {
            throw KernelError.invalid("候选草稿来自别的作品")
        }
        guard baselineSeq == store.lastSeq else { throw KernelError.invalid("工程已改，请重新生成") }
        for id in ids {
            guard let d = live[id], d.status == .open, !d.steps.isEmpty, try reviewRoundID(for: id) == nil else {
                throw KernelError.invalid("草稿 \(id) 不是可提交的候选")
            }
            try editable(id)
        }
        guard try reviewRound(roundID) == nil else { throw KernelError.invalid("这轮审阅已提交") }

        try write {
            guard try store.db.scalar("SELECT IFNULL(MAX(seq), 0) FROM journal") == String(baselineSeq) else {
                throw KernelError.invalid("工程已改，请重新生成")
            }
            try run("INSERT INTO review_round(id, baseline, state) VALUES (?, ?, 'pending')",
                    [.text(roundID), .int(baselineSeq)])
            for (position, candidate) in candidates.enumerated() {
                let id = candidate.draft.id
                try run("INSERT INTO review_round_member(draft_id, round_id, position) VALUES (?, ?, ?)",
                        [.int(id), .text(roundID), .int(Int64(position))])
                try run("UPDATE draft SET status = 'pending', title = ? "
                        + "WHERE id = ? AND status = 'open' AND baseline = ?",
                        [.text(candidate.title), .int(id), .int(baselineSeq)])
                guard store.db.changes == 1 else {
                    throw KernelError.invalid("草稿 \(id) 已变化或基线不同，请重新生成")
                }
            }
        }
        for candidate in candidates {
            let id = candidate.draft.id
            live[id]!.status = .pending
            live[id]!.title = candidate.title
            live[id]!.undone = []
            announce(id, .proposed, .pending, live[id]!.actor)
        }
        return ReviewRound(roundID: roundID, baselineSeq: baselineSeq, draftIDs: ids,
                           state: .pending, chosenDraftID: nil)
    }

    func reviewRoundID(for draft: Int64) throws -> String? {
        let q = try store.db.prepare("SELECT round_id FROM review_round_member WHERE draft_id = ?")
        defer { q.finalize() }
        try q.bind(1, draft)
        return try q.step() ? q.text(0) : nil
    }

    /// 指定轮查主键，重开时通过待审索引查可恢复的轮。
    func reviewRound(_ id: String) throws -> ReviewRound? { try reviewRounds(id).first }

    func reviewRounds(_ id: String? = nil) throws -> [ReviewRound] {
        let predicate = id == nil ? "state = 'pending' ORDER BY id" : "id = ?"
        let q = try store.db.prepare("SELECT id, baseline, state, chosen_draft FROM review_round WHERE " + predicate)
        defer { q.finalize() }
        if let id { try q.bind(1, id) }
        let members = try store.db.prepare(
            "SELECT draft_id FROM review_round_member WHERE round_id = ? ORDER BY position")
        defer { members.finalize() }
        var rounds: [ReviewRound] = []
        while try q.step() {
            guard let id = q.text(0), let raw = q.text(2), let state = ReviewRound.State(rawValue: raw) else {
                throw KernelError.corrupt("审阅轮记录读不出来")
            }
            members.reset()
            try members.bind(1, id)
            var ids: [Int64] = []
            while try members.step() { ids.append(members.int64(0)) }
            let baseline = q.int64(1)
            rounds.append(ReviewRound(roundID: id, baselineSeq: baseline, draftIDs: ids,
                                      state: state == .pending && baseline != store.lastSeq ? .stale : state,
                                      chosenDraftID: q.isNull(3) ? nil : q.int64(3)))
        }
        return rounds
    }
}

extension Engine {
    /// 本机提交入口。开跑前取 lastSeq，成稿后一次提交全部候选；自动采用设置不参与。
    public func submitForReview(roundID: String, baselineSeq: Int64,
                                candidates: [(draft: ReviewDraftReference, title: String)],
                                policy: ReviewPolicy) throws -> ReviewRound {
        try drafts.submitForReview(roundID: roundID, baselineSeq: baselineSeq, candidates: candidates, policy: policy)
    }

    /// 由本机用户选版。一条采用日志、兄弟版的关闭、轮状态和请求回执一起提交。
    public func chooseReviewDraft(roundID: String, draft: ReviewDraftReference, actor: String,
                                  requestKey: String? = nil) throws -> DraftOutcome {
        guard draft.work == drafts.work else { throw KernelError.invalid("草稿来自别的作品") }
        return try drafts.adopt(draft.id, actor: actor, requestKey: requestKey, roundID: roundID)
    }

    public func reviewRound(_ roundID: String) throws -> ReviewRound? { try drafts.reviewRound(roundID) }

    /// 还没选择或取消的轮，包含基线已过期的轮，供重开时恢复。
    public func pendingReviewRounds() throws -> [ReviewRound] { try drafts.reviewRounds() }
}
