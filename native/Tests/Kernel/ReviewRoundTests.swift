// 强杀由子进程的 SQLite 写入回调触发，提交后以选版回执为信号，两边都不用定时器。
// 外盘繁忙时可能超过 5 秒：两次子进程强杀、重开和升级留底均走真实落盘。
import Foundation
@testable import Kernel
import SQLite3
import Testing

@Suite struct ReviewRoundTests {
    private typealias Candidate = (draft: ReviewDraftReference, title: String)
    private static let user = "user"
    private static let roundID = "round"
    private static let key = "pick"
    static let childFlag = "--review-round-child"

    private func makeProject(_ name: String, count: Int = 3, auto: Bool = false) async throws
        -> (engine: Engine, path: String, baseline: Int64, candidates: [Candidate]) {
        let path = try scratchDirectory("review-" + name) + "/project.sqlite"
        let engine = try Engine.open(path, options: StoreOptions(foreground: ForegroundActivity()))
        if auto { _ = try await engine.setAutoAdopt(true, actor: Self.user) }
        let baseline = await engine.lastSeq
        var candidates: [Candidate] = []
        for i in 0..<count { candidates.append(try await candidate(engine, i)) }
        return (engine, path, baseline, candidates)
    }

    private func addText(_ id: String) -> AddText {
        AddText(track: "t1", id: id, start: 0, end: second, title: Title(text: id, size: 64), x: 500, y: 900)
    }

    private func candidate(_ engine: Engine, _ i: Int) async throws -> Candidate {
        let title = "v\(i)"
        let change = try await engine.performInDraft(name: AddText.name, params: CanonicalJSON.encode(addText(title)),
                                                      actor: "agent:editor/\(i)")
        let draft = try #require(try await engine.draft(change.draft))
        return (draft.reviewReference, title)
    }

    private func submit(_ engine: Engine, _ baseline: Int64, _ candidates: [Candidate]) async throws -> ReviewRound {
        try await engine.submitForReview(roundID: Self.roundID, baselineSeq: baseline, candidates: candidates,
                                         policy: .compareThree)
    }

    private func choose(_ engine: Engine, _ draft: ReviewDraftReference) async throws -> DraftOutcome {
        try await engine.chooseReviewDraft(roundID: Self.roundID, draft: draft, actor: Self.user, requestKey: Self.key)
    }

    @Test func projectPackageClearsReviewSession() async throws {
        let (engine, path, baseline, candidates) = try await makeProject("package")
        let sourceID = "source-only-review-round-marker"
        let source = try await engine.submitForReview(roundID: sourceID, baselineSeq: baseline, candidates: candidates,
                                                      policy: .compareThree)
        let file = try scratchDirectory("review-package-out") + "/export.sqlite"
        _ = try await engine.exportProject(to: file)
        #expect(try await engine.reviewRound(sourceID) == source)
        await engine.close()

        #expect(try rawInt(file, "SELECT count(*) FROM review_round") == 0)
        #expect(try rawInt(file, "SELECT count(*) FROM review_round_member") == 0)
        let bytes = try Data(contentsOf: URL(fileURLWithPath: file))
        #expect(bytes.range(of: Data(sourceID.utf8)) == nil)

        // 也给导入一个确实含有旧轮的单文件，独立验证导入自己的清理边界。
        try rawExec(path, "PRAGMA journal_mode=DELETE", durable: false)
        let library = try Library.open(try scratchDirectory("review-package-library"))
        for input in [file, path] {
            let item = try await library.createProject(fromExport: input, name: URL(fileURLWithPath: input).lastPathComponent)
            let imported = try library.open(item.id)
            #expect(try await imported.reviewRound(sourceID) == nil)
            var fresh: [Candidate] = []
            for index in candidates.indices { fresh.append(try await candidate(imported, index)) }
            #expect(fresh.map(\.draft.id) == source.draftIDs)
            let round = try await submit(imported, imported.lastSeq, fresh)
            #expect(round.state == .pending && round.draftIDs == source.draftIDs)
            await imported.close()
        }
    }

    @Test func threeOnSameBaselineAndReplayAfterReopen() async throws {
        let (engine, path, baseline, candidates) = try await makeProject("choose")
        let before = await engine.document()
        let order = [candidates[2], candidates[1], candidates[0]]
        let round = try await submit(engine, baseline, order)
        #expect(round.draftIDs == order.map(\.draft.id) && round.state == .pending && round.chosenDraftID == nil)
        #expect(await engine.lastSeq == baseline)
        #expect(await engine.liveDrafts().map(\.baseline) == Array(repeating: baseline, count: 3))
        #expect(await engine.liveDrafts().map(\.title) == candidates.map(\.title))
        let picked = candidates[1].draft
        let preview = try await engine.draft(picked.id)?.document
        guard case .adopted(picked.id, let receipt) = try await choose(engine, picked) else {
            Issue.record("第二版未采用")
            return
        }
        #expect(!receipt.duplicate && receipt.seq == baseline + 1)
        #expect(await engine.document() == preview)
        await engine.close()

        let reopened = try Engine.open(path)
        let replay = Receipt(seq: receipt.seq, diff: receipt.diff, duplicate: true)
        #expect(try await choose(reopened, picked) == .adopted(draft: picked.id, receipt: replay))
        #expect(try await reopened.adoptDraft(picked.id, actor: Self.user, requestKey: Self.key)
                == .adopted(draft: picked.id, receipt: replay))
        await #expect(throws: KernelError.self) { try await choose(reopened, candidates[0].draft) }
        #expect(try await reopened.entries(after: baseline, limit: 4).map(\.name) == ["adopt_draft"])
        #expect(try await reopened.pendingReviewRounds().isEmpty)
        let chosen = try #require(try await reopened.reviewRound(Self.roundID))
        #expect(chosen.state == .chosen && chosen.chosenDraftID == picked.id && chosen.draftIDs == round.draftIDs)
        for candidate in candidates {
            let draft = try #require(try await reopened.draft(candidate.draft.id))
            #expect(draft.status == (draft.id == picked.id ? .adopted : .discarded))
            #expect(draft.closedBy == Self.user && draft.steps.isEmpty)
        }
        _ = try await reopened.undo(actor: Self.user)
        #expect(await reopened.document() == before)
        await reopened.close()
    }

    @Test func rejectsMixedBaselinesAndEditsEvenIfUndone() async throws {
        let (engine, _, start, early) = try await makeProject("mixed", count: 1)
        _ = try await engine.perform(addText("user-edit"), actor: Self.user)
        _ = try await engine.undo(actor: Self.user)
        let current = await engine.lastSeq
        let candidates = early + [try await candidate(engine, 1), try await candidate(engine, 2)]
        await #expect(throws: KernelError.self) { try await submit(engine, start, candidates) }
        await #expect(throws: KernelError.self) { try await submit(engine, current, candidates) }
        #expect(try await engine.pendingReviewRounds().isEmpty)
        #expect(await engine.liveDrafts().map(\.status) == [.open, .open, .open])
        await engine.close()
    }

    @Test func roundStaysStaleAfterUndoAndReopen() async throws {
        let (engine, path, baseline, candidates) = try await makeProject("stale")
        _ = try await submit(engine, baseline, candidates)
        _ = try await engine.perform(addText("user-edit"), actor: Self.user)
        _ = try await engine.undo(actor: Self.user)
        await #expect(throws: KernelError.self) { try await choose(engine, candidates[0].draft) }
        await engine.close()
        let reopened = try Engine.open(path, options: StoreOptions(draftFarBehind: 0))
        #expect(try await reopened.pendingReviewRounds().map(\.state) == [.stale])
        #expect(await reopened.liveDrafts().map(\.baseline) == [baseline, baseline, baseline])
        await #expect(throws: KernelError.self) { try await reopened.rebaseDraft(candidates[0].draft.id, actor: Self.user) }
        await #expect(throws: KernelError.self) { try await reopened.adoptDraft(candidates[0].draft.id, actor: Self.user) }
        #expect(await reopened.lastSeq == baseline + 2)
        await reopened.close()
    }

    @Test func rejectsForeignDraftEvenWithIdenticalIDAndBaseline() async throws {
        let (local, _, baseline, candidates) = try await makeProject("local")
        let (other, _, _, foreign) = try await makeProject("foreign", count: 1)
        #expect(candidates[0].draft.id == foreign[0].draft.id)
        let mixed = [foreign[0], candidates[1], candidates[2]]
        await #expect(throws: KernelError.self) { try await submit(local, baseline, mixed) }
        _ = try await submit(local, baseline, candidates)
        await #expect(throws: KernelError.self) { try await choose(local, foreign[0].draft) }
        #expect(await local.lastSeq == baseline)
        #expect(try await local.reviewRound(Self.roundID)?.state == .pending)
        await local.close()
        await other.close()
    }

    @Test(arguments: [1, 3])
    func autoAdoptDoesNotPickOnSubmitOrRestore(count: Int) async throws {
        let (engine, path, baseline, candidates) = try await makeProject("auto", count: count, auto: true)
        if count == 1 {
            await #expect(throws: KernelError.self) { try await submit(engine, baseline, candidates) }
        }
        let round = try await engine.submitForReview(roundID: Self.roundID, baselineSeq: baseline, candidates: candidates,
                                                     policy: count == 1 ? .manualOnly : .compareThree)
        let picked = candidates[0].draft
        #expect(await engine.autoAdoptQueue.isEmpty)
        #expect(await engine.lastSeq == baseline)
        for actor in ["agent:editor", "auto:agent:editor", "other"] {
            await #expect(throws: KernelError.self) {
                try await engine.chooseReviewDraft(roundID: Self.roundID, draft: picked, actor: actor)
            }
        }
        await engine.close()
        let reopened = try Engine.open(path)
        await reopened.waitForAutoAdopts()
        #expect(await reopened.autoAdopt)
        #expect(await reopened.lastSeq == baseline)
        #expect(try await reopened.pendingReviewRounds() == [round])
        #expect(await reopened.liveDrafts().map(\.status) == Array(repeating: .pending, count: count))
        // 旧采用入口也按选版语义关闭兄弟版。
        guard case .adopted = try await reopened.adoptDraft(picked.id, actor: Self.user) else {
            Issue.record("用户采用失败")
            return
        }
        #expect(await reopened.liveDrafts().isEmpty)
        #expect(try await reopened.reviewRound(Self.roundID)?.chosenDraftID == picked.id)
        await reopened.close()
    }

    @Test func withdrawingACandidateCancelsSelection() async throws {
        let (engine, path, baseline, candidates) = try await makeProject("withdraw")
        _ = try await submit(engine, baseline, candidates)
        try await engine.discardDraft(candidates[0].draft.id, actor: Self.user)
        await engine.close()

        let reopened = try Engine.open(path)
        #expect(try await reopened.reviewRound(Self.roundID)?.state == .cancelled)
        await #expect(throws: KernelError.self) { try await choose(reopened, candidates[1].draft) }
        #expect(await reopened.lastSeq == baseline)
        await reopened.close()
    }

    @Test func writeDenialRollsBackSelectionAndLeavesKeyAvailable() async throws {
        let (engine, path, baseline, candidates) = try await makeProject("denied")
        let round = try await submit(engine, baseline, candidates)
        let selected = candidates[1].draft
        let before = await engine.document()
        try await engine.reviewSQL("PRAGMA query_only=ON")
        await #expect(throws: KernelError.self) { try await choose(engine, selected) }
        try await engine.reviewSQL("PRAGMA query_only=OFF")
        // 在日志、各版和轮状态都已写入事务后拒绝回执写入。
        try rawExec(path, "CREATE TRIGGER fail_review BEFORE INSERT ON request BEGIN SELECT RAISE(ABORT, 'write denied'); END")
        await #expect(throws: KernelError.self) { try await choose(engine, selected) }
        #expect(await engine.document() == before)
        #expect(try await engine.reviewRound(Self.roundID) == round)
        #expect(await engine.liveDrafts().map(\.status) == [.pending, .pending, .pending])
        #expect(try rawInt(path, "SELECT count(*) FROM draft_step") == 3)
        #expect(try rawInt(path, "SELECT count(*) FROM journal") == baseline)
        #expect(try rawInt(path, "SELECT count(*) FROM request") == 0)
        try rawExec(path, "DROP TRIGGER fail_review")
        guard case .adopted(_, let receipt) = try await choose(engine, selected) else {
            Issue.record("恢复写入后不能重试原请求")
            return
        }
        #expect(!receipt.duplicate && receipt.seq == baseline + 1)
        await engine.close()
    }

    @Test(arguments: [false, true])
    func killBeforeOrAfterCommitKeepsWholeRound(afterCommit: Bool) async throws {
        let (engine, path, baseline, candidates) = try await makeProject("kill")
        let pending = try await submit(engine, baseline, candidates)
        let before = await engine.document()
        let selected = candidates[1].draft
        let preview = try await engine.draft(selected.id)?.document
        await engine.close()

        try CrashHarness.killAtCheckpoint([Self.childFlag, path, String(selected.id), String(candidates[0].draft.id),
                                            afterCommit ? "after" : "inside"])

        let reopened = try Engine.open(path)
        let restored = try #require(try await reopened.reviewRound(Self.roundID))
        let expected: [DraftStatus] = afterCommit ? [.discarded, .adopted, .discarded] : [.pending, .pending, .pending]
        for (candidate, status) in zip(candidates, expected) {
            #expect(try await reopened.draft(candidate.draft.id)?.status == status)
        }
        #expect(await reopened.lastSeq == baseline + (afterCommit ? 1 : 0))
        #expect(await reopened.document() == (afterCommit ? preview : before))
        #expect(try rawInt(path, "SELECT count(*) FROM request") == (afterCommit ? 1 : 0))
        if afterCommit {
            #expect(restored.state == .chosen && restored.chosenDraftID == selected.id)
        } else {
            #expect(restored == pending)
        }
        guard case .adopted(_, let receipt) = try await choose(reopened, selected) else {
            Issue.record("重开后没收到选版回执")
            return
        }
        #expect(receipt.seq == baseline + 1 && receipt.duplicate == afterCommit)
        await reopened.close()
    }

    @Test func upgradesSchema2WithBackupAndRejectsSchema3InOldReader() async throws {
        let (engine, path, baseline, candidates) = try await makeProject("schema", auto: true)
        await engine.close()
        try rawExec(path, """
            DROP TABLE review_round_member;
            DROP TABLE review_round;
            UPDATE meta SET value = '2' WHERE key = 'schema';
            """, durable: false)
        let original = try fileState(path).0
        let old = ["schema": "2", "diff_format": "clip-v6", "time_base": "\(TimeBase.perSecond)"]
        try Store.checkFormat(Connection(path: path, readOnly: true), allowUpgradable: false, expected: old)
        var denied = StoreOptions()
        denied.backup.clone = { _, _ in throw KernelError.io("拒写留底") }
        denied.backup.copy = denied.backup.clone
        #expect(throws: KernelError.self) { try Engine.open(path, options: denied) }
        #expect(try fileState(path).0 == original)

        let upgraded = try Engine.open(path)
        let round = try await submit(upgraded, baseline, candidates)
        await upgraded.close()
        let backups = FormatBackup.directory(for: path)
        let copies = try FileManager.default.contentsOfDirectory(atPath: backups)
        try #require(copies.count == 1)
        let backup = copies[0]
        #expect(backup.hasPrefix("schema-2-"))
        let kept = backups + "/" + backup + "/project.sqlite"
        #expect(try fileState(kept).0 == original)
        #expect(try rawInt(kept, "SELECT count(*) FROM draft WHERE status = 'open'") == 3)
        #expect(try rawInt(path, "SELECT count(*) FROM meta WHERE key = 'schema' AND value = '3'") == 1)
        do {
            try Store.checkFormat(Connection(path: path, readOnly: true), allowUpgradable: false, expected: old)
            Issue.record("认 schema 2 的读库逻辑打开了 schema 3")
        } catch let KernelError.corrupt(message) {
            #expect(message.contains("schema 是 3，本版本认 2") && message.contains("请用新版本打开"))
        }
        let reopened = try Engine.open(path)
        #expect(try await reopened.pendingReviewRounds() == [round])
        #expect(await reopened.lastSeq == baseline)
        await reopened.close()
    }

    static func selectInChild(_ args: [String]) async -> Int32 {
        do {
            guard args.count == 4, let id = Int64(args[1]), let sibling = Int64(args[2]) else { return 1 }
            let engine = try Engine.open(args[0])
            guard let draft = try await engine.draft(id) else { return 2 }
            if args[3] == "inside" { await engine.killWhenClosingSibling(sibling) }
            guard case .adopted = try await engine.chooseReviewDraft(roundID: roundID, draft: draft.reviewReference,
                                                                     actor: user, requestKey: key) else { return 3 }
            if args[3] == "after" { CrashHarness.holdForKill() }
            return 4
        } catch {
            print(error)
            return 5
        }
    }
}

private extension Engine {
    func reviewSQL(_ sql: String) throws { try drafts.store.db.exec(sql) }

    func killWhenClosingSibling(_ sibling: Int64) {
        // 回调在 SQLite 执行兄弟版 UPDATE 时同步进入，这时选中版的 UPDATE 已执行。
        sqlite3_update_hook(drafts.store.db.handle, { context, op, _, table, rowID in
            guard op == SQLITE_UPDATE, let table, String(cString: table) == "draft",
                  rowID == Int64(Int(bitPattern: context)) else { return }
            CrashHarness.holdForKill()
        }, UnsafeMutableRawPointer(bitPattern: Int(sibling)))
    }
}
