import Foundation
import Kernel
import Testing

@MainActor
private final class JournalInput {
    var seq: Int64
    var reads: [Range<Int64>] = []
    var fail = false
    var holdNext = false
    let started = AsyncStream<Void>.makeStream()
    var release: CheckedContinuation<Void, Never>?

    init(_ seq: Int64) { self.seq = seq }

    func model() -> JournalPage {
        JournalPage(head: { await self.seq }, read: { try await self.read(after: $0, limit: $1) })
    }

    private func read(after: Int64, limit: Int) async throws -> [JournalRow] {
        let range = (after + 1)..<(after + 1 + Int64(limit))
        reads.append(range)
        if holdNext {
            holdNext = false
            await withCheckedContinuation {
                release = $0
                started.continuation.yield(())
            }
        }
        if fail { throw KernelError.io("合成读取错误") }
        return range.map { journalRow($0) }
    }
}

private func journalRow(_ seq: Int64 = 1, _ name: String = "split_clip", _ actor: String = "user",
                        _ params: String = "{}") -> JournalRow {
    JournalRow(seq: seq, at: 1234, actor: actor, name: name, params: params, registry: .standard)
}

@MainActor
struct JournalPageTests {
    @Test(arguments: [Int64(0), 20, 21, 1_000_000])
    func firstPage(_ head: Int64) async {
        let input = JournalInput(head), page = input.model()
        page.open()
        await page.pending?.value
        let start = max(0, head - 20)
        #expect(page.rows.map(\.id) == Array(((start + 1)..<(head + 1)).reversed()))
        #expect(input.reads.count == (head == 0 ? 0 : 1))
        #expect(page.hasOlder == (head > 20))
        #expect(!page.failed && !page.loading)
    }

    @Test func frozenPages() async {
        let input = JournalInput(41), page = input.model()
        page.open()
        await page.pending?.value
        page.older()
        await page.pending?.value
        input.seq = 42
        page.changed(seq: 42)
        #expect(page.hasUpdates && page.pending == nil)
        #expect(page.rows.map(\.id) == Array((Int64(2)...21).reversed()))
        page.older()
        await page.pending?.value
        #expect(page.rows.map(\.id) == [1])
        page.newer()
        await page.pending?.value
        #expect(page.rows.map(\.id) == Array((Int64(2)...21).reversed()))
        page.newer()
        await page.pending?.value
        #expect(page.rows.first?.id == 41 && page.hasUpdates)
        page.latest()
        await page.pending?.value
        #expect(input.reads == [22..<42, 2..<22, 1..<2, 2..<22, 22..<42, 23..<43])
        #expect(!page.hasUpdates && !page.hasNewer && input.seq == 42)
    }

    @Test func coalescedWhileOpening() async {
        let input = JournalInput(1), page = input.model()
        input.holdNext = true
        var starts = input.started.stream.makeAsyncIterator()
        page.open()
        let first = page.pending
        _ = await starts.next()
        input.seq = 25
        page.changed(seq: 10)
        page.changed(seq: 25)
        input.release?.resume()
        await first?.value
        await page.pending?.value
        #expect(input.reads == [1..<2, 6..<26])
        #expect(page.rows.first?.id == 25)
    }

    @Test func lateResultAfterNavigationOrClose() async {
        let input = JournalInput(41), page = input.model()
        var starts = input.started.stream.makeAsyncIterator()
        page.open()
        await page.pending?.value
        for closing in [false, true] {
            input.holdNext = true
            page.older()
            let late = page.pending
            _ = await starts.next()
            if closing {
                page.close()
                page.changed(seq: 43)
                #expect(page.pending == nil && page.rows.isEmpty)
            } else {
                input.seq = 42
                page.latest()
                await page.pending?.value
            }
            input.release?.resume()
            await late?.value
            #expect(page.rows.first?.id == (closing ? nil : 42))
        }
        #expect(input.reads == [22..<42, 2..<22, 23..<43, 3..<23])
    }

    @Test func failedPagePreservesCursor() async {
        let input = JournalInput(41), page = input.model()
        page.open()
        await page.pending?.value
        input.fail = true
        page.older()
        await page.pending?.value
        #expect(page.failed && page.hasOlder && !page.hasNewer)
        #expect(page.rows.map(\.id) == Array((Int64(22)...41).reversed()))
    }

    @Test func actionsAndSources() {
        let edit = journalRow(1, "split_clip", "user", #"{"clip":"A"}"#)
        #expect(edit.source == "你" && edit.action == "分割片段" && edit.detail == "片段 · A")
        #expect(edit.date == Date(timeIntervalSince1970: 1.234))
        for actor in ["user", "auto:agent:A"] {
            let row = journalRow(2, "adopt_draft", actor, #"{"title":"片头","author":"agent:A","steps":[{},{}]}"#)
            #expect(row.action == "采用「片头」" && row.detail == "提出者 · Agent · A")
            #expect(row.source == (actor == "user" ? "你" : "自动采用"))
            #expect(row.identifiers == "\(actor) · agent:A")
        }
        let undo = journalRow(3, "undo", "agent:A", #"{"of":2,"command":"adopt_draft"}"#)
        #expect(undo.action == "撤销" + (CommandRegistry.standard.action("adopt_draft") ?? "adopt_draft"))
        #expect(undo.detail == "关联第 2 步" && undo.source == "Agent · A")
        let redo = journalRow(4, "redo", "user", #"{"of":3}"#)
        #expect(redo.action == "重做" && redo.detail == "关联第 3 步")
        let unknown = journalRow(5, "future", "external", "?")
        #expect(unknown.action == "future" && unknown.source == "external" && unknown.id == 5)
    }
}
