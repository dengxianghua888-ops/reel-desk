// 请求键（S10「同一请求发两次只执行一次」）：提交后回执没发出去进程就没了，重开后重发认得出；同一个键换了
// 参数报错、什么都不做；不合法的不记键；草稿丢了以后重发回上次的回执；两个执行者的键互不相干；旧库补表。
import Foundation
import Kernel
import Testing

private let agent = "agent:a 1.0"

/// 素材 a1 和片段 a（0–6 秒），日志 2 条。前台计数各用各的，别的测试占着前台不影响自动采用。
private func opened(_ name: String) async throws -> (Engine, String) {
    let path = try scratchDirectory("request-" + name) + "/p.sqlite"
    let engine = try Engine.open(path, options: StoreOptions(foreground: ForegroundActivity()))
    _ = try await engine.perform(importAsset(), actor: "user")
    _ = try await engine.perform(InsertClip(track: "v1", clip: clip("a", start: 0, length: 6 * second)), actor: "user")
    return (engine, path)
}

private func split(_ id: String, at t: Ticks, _ newID: String) -> SplitClip { SplitClip(clip: id, at: t, newID: newID) }

private func title(_ id: String, at start: Ticks = 0) throws -> Data {
    try CanonicalJSON.encode(AddText(track: "t1", id: id, start: start, end: start + second, title: Title(text: id, size: 64),
                                     x: 500, y: 900))
}

@Suite struct RequestKeyTests {
    /// 回执发出前进程就没了：库文件和 -wal 在那一刻的样子复制出来重开，用同一个键重发，拿到上次那一步，日志不多。
    @Test func retryAfterCrashGetsTheSameStep() async throws {
        let (engine, path) = try await opened("crash")
        let cut = try await engine.perform(split("a", at: second, "a2"), actor: agent, requestKey: "k1")
        let undone = try #require(try await engine.undo(actor: agent, requestKey: "u1"))
        let copy = try scratchDirectory("request-crash-copy") + "/p.sqlite"
        for suffix in ["", "-wal"] { try FileManager.default.copyItem(atPath: path + suffix, toPath: copy + suffix) }
        await engine.close()

        let reopened = try Engine.open(copy)
        let again = try await reopened.perform(split("a", at: second, "a2"), actor: agent, requestKey: "k1")
        #expect(!cut.duplicate && again == Receipt(seq: cut.seq, diff: cut.diff, duplicate: true))
        #expect(try await reopened.undo(actor: agent, requestKey: "u1") == Receipt(seq: undone.seq, diff: undone.diff, duplicate: true))
        #expect(await reopened.lastSeq == 4)
        #expect(await reopened.document().clip("a2") == nil)
        await reopened.close()
        #expect(try rawInt(copy, "SELECT count(*) FROM journal WHERE name = 'split_clip'") == 1)
    }

    /// 同一个键换了参数、换了命令都报错，什么都不做；没得撤时回 nil 也记下，重发照样回 nil，不撤后来的一步。
    @Test func sameKeyForSomethingElseIsRefused() async throws {
        let (engine, _) = try await opened("other")
        _ = try await engine.perform(split("a", at: second, "a2"), actor: agent, requestKey: "k")
        let before = await engine.document()
        await #expect(throws: KernelError.self) { try await engine.perform(split("a2", at: 3 * second, "a3"), actor: agent, requestKey: "k") }
        await #expect(throws: KernelError.self) { try await engine.undo(actor: agent, requestKey: "k") }
        await #expect(throws: KernelError.self) { try await engine.performInDraft(name: "add_text", params: title("x"), actor: agent, requestKey: "k") }
        await #expect(throws: KernelError.self) { try await engine.perform(split("a", at: second, "a2"), actor: agent, requestKey: "") }
        #expect(await engine.document() == before)
        #expect(await engine.lastSeq == 3)
        #expect(await engine.openDraft(of: agent) == nil)

        _ = try await engine.undo(actor: "user")
        _ = try await engine.undo(actor: "user")
        _ = try await engine.undo(actor: "user")
        #expect(try await engine.undo(actor: "user", requestKey: "n") == nil)
        _ = try await engine.redo(actor: "user")
        #expect(try await engine.undo(actor: "user", requestKey: "n") == nil)
        #expect(await engine.canUndo)
        await engine.close()
    }

    /// 命令不合法时不记键：修好参数用同一个键能做成，再重发才是重发。
    @Test func invalidCommandLeavesTheKeyFree() async throws {
        let (engine, _) = try await opened("invalid")
        await #expect(throws: KernelError.self) { try await engine.perform(split("zz", at: second, "z2"), actor: agent, requestKey: "k") }
        let done = try await engine.perform(split("a", at: second, "a2"), actor: agent, requestKey: "k")
        #expect(!done.duplicate && done.seq == 3)
        #expect(try await engine.perform(split("a", at: second, "a2"), actor: agent, requestKey: "k").duplicate)
        await engine.close()
    }

    /// SQLite 拒写请求行时，草稿和步骤也必须回滚。移开故障后，同一个键还能执行。
    @Test(arguments: [false, true]) func toolRequestWriteFailureRollsBackTheDraft(discard: Bool) async throws {
        let (engine, path) = try await opened("tool-transaction")
        let first = try await engine.performInDraft(name: "add_text", params: title("x"), actor: agent)
        let before = try #require(try await engine.draft(first.draft))
        let request = ToolRequest(key: "t", tool: discard ? "discard_draft" : "import_media", arguments: "{}")
        let batch = [(name: "add_text", params: try title("y", at: 2 * second))]
        func perform() async throws -> DraftReceipt? {
            if discard { return try await engine.discardDraft(nil, actor: agent, request: request) }
            return try await engine.performInDraft(batch, actor: agent, basis: before.basis, request: request)
        }
        try rawExec(path, "CREATE TRIGGER reject_request BEFORE INSERT ON request BEGIN SELECT RAISE(ABORT, 'write failed'); END")
        await #expect(throws: KernelError.self) { try await perform() }
        let after = try #require(try await engine.draft(first.draft))
        #expect(after.status == .open && after.steps == before.steps && after.document == before.document)
        #expect(try rawInt(path, "SELECT count(*) FROM draft WHERE status = 'open'") == 1)
        #expect(try rawInt(path, "SELECT count(*) FROM draft_step") == 1)
        #expect(try rawInt(path, "SELECT count(*) FROM request") == 0)
        try rawExec(path, "DROP TRIGGER reject_request")
        #expect(try await perform()?.duplicate == false)
        #expect(try await perform()?.duplicate == true)
        await engine.close()
    }

    @Test func explicitToolDiscardCanReplayTheOldRequestRow() async throws {
        let (engine, path) = try await opened("old-discard")
        let r = try await engine.performInDraft(name: "add_text", params: title("x"), actor: agent)
        try await engine.discardDraft(r.draft, actor: agent)
        await engine.close()
        try rawExec(path, "INSERT INTO request(actor,key,command,draft,at) VALUES ('\(agent)', 'old', 'draft\ndiscard\n\(r.draft)', \(r.draft), 1)")
        let reopened = try Engine.open(path)
        let again = try await reopened.toolReplay(actor: agent, key: "old", tool: "discard_draft",
                                                  arguments: #"{"draft":\#(r.draft)}"#)
        #expect(again?.draft == r.draft && again?.duplicate == true && again?.draftStatus == .discarded)
        await #expect(throws: KernelError.self) {
            try await reopened.toolReplay(actor: agent, key: "old", tool: "discard_draft", arguments: "{}")
        }
        await reopened.close()
    }

    /// 草稿：改、撤、提交、丢都认键；草稿丢了以后重发，回上次的回执，状态是 discarded，也不开新草稿。
    @Test func draftCallsReplayEvenAfterDiscard() async throws {
        let (engine, path) = try await opened("draft")
        let first = try await engine.performInDraft(name: "add_text", params: title("x"), actor: agent, requestKey: "t1")
        _ = try await engine.performInDraft(name: "add_text", params: title("y", at: 2 * second), actor: agent, requestKey: "t2")
        let again = try await engine.performInDraft(name: "add_text", params: title("x"), actor: agent, requestKey: "t1")
        #expect(!first.duplicate && first.draftStatus == .open && again.duplicate && again.draftStatus == .open)
        #expect(again.draft == first.draft && again.steps == 1 && again.baseline == first.baseline && again.diff == first.diff)
        #expect(try await engine.undoInDraft(actor: agent, requestKey: "u")?.steps == 1)
        #expect(try await engine.undoInDraft(actor: agent, requestKey: "u")?.duplicate == true)
        #expect(try await engine.draft(first.draft)?.steps.count == 1)

        let proposed = try await engine.propose(actor: agent, title: "加标题", requestKey: "p")
        let reproposed = try await engine.propose(actor: agent, title: "加标题", requestKey: "p")
        #expect(proposed.outcome == .pending(draft: first.draft) && !proposed.duplicate && proposed.draftStatus == .pending)
        #expect(reproposed.outcome == proposed.outcome && reproposed.duplicate && reproposed.draftStatus == .pending)
        let request = ToolRequest(key: "d", tool: "discard_draft", arguments: #"{"draft":\#(first.draft)}"#)
        #expect(try await engine.discardDraft(first.draft, actor: agent, request: request)?.duplicate == false)
        #expect(try await engine.discardDraft(first.draft, actor: agent, request: request)?.duplicate == true)

        let late = try await engine.performInDraft(name: "add_text", params: title("x"), actor: agent, requestKey: "t1")
        #expect(late.duplicate && late.draftStatus == .discarded && late.diff == first.diff && late.draft == first.draft)
        #expect(try await engine.propose(actor: agent, title: "加标题", requestKey: "p").draftStatus == .discarded)
        #expect(await engine.openDraft(of: agent) == nil)
        await engine.close()
        #expect(try rawInt(path, "SELECT count(*) FROM journal") == 2)
    }

    /// 开着自动采用时提交当场并进工程：重发回同一条 adopt_draft，不再采用一次。
    @Test func autoAdoptedProposeReplaysTheAdoption() async throws {
        let (engine, _) = try await opened("auto")
        _ = try await engine.setAutoAdopt(true, actor: "user")
        _ = try await engine.performInDraft(name: "add_text", params: title("x"), actor: agent)
        let first = try await engine.propose(actor: agent, title: "加标题", requestKey: "p")
        guard case .adopted(_, let receipt) = first.outcome else { throw ScratchError(description: "应当当场采用") }
        let again = try await engine.propose(actor: agent, title: "加标题", requestKey: "p")
        #expect(again.duplicate && again.outcome == first.outcome && again.draftStatus == .adopted)
        #expect(await engine.lastSeq == receipt.seq)
        await engine.close()
    }

    /// 两个执行者用同一个键互不影响；旧库（没有 request 表）打开时补上表。
    @Test func keysBelongToTheirActorAndOldLibrariesGetTheTable() async throws {
        let (engine, path) = try await opened("actors")
        await engine.close()
        try rawExec(path, "DROP TABLE request", durable: false)
        let reopened = try Engine.open(path)
        let mine = try await reopened.perform(split("a", at: second, "a2"), actor: agent, requestKey: "k")
        let theirs = try await reopened.perform(split("a2", at: 3 * second, "a3"), actor: "agent:b 1.0", requestKey: "k")
        #expect(!mine.duplicate && !theirs.duplicate && theirs.seq == mine.seq + 1)
        #expect(try await reopened.perform(split("a", at: second, "a2"), actor: agent, requestKey: "k") == Receipt(seq: mine.seq, diff: mine.diff, duplicate: true))
        await reopened.close()
        #expect(try rawInt(path, "SELECT count(*) FROM request") == 2)
    }
}
