// 工具没做成时回执里写什么：库和系统报的错只给写死的整句，原文（可能带路径）进本机日志；我们自己写的话一个字不改。
@testable import Agent
import Foundation
import Kernel
import SQLite3
import Testing

private let agent = "agent:测试 1.0"
private let secret = "/Users/某人/片 库/工程.db"
private let unchanged = "。草稿和工程都没有改动。", noWrite = "没有落盘，草稿和工程都没有改动：", noImport = "导入没成，草稿和工程都没有改动："
private let next = "，没做成；再试一次，还不行请用户重新打开作品"
private let still = "还不支持：动图.gif：是 3 帧的多帧图，只支持单帧的图片"

private func said(_ r: ToolResult?) -> String { r?.content.first?["text"]?.stringValue ?? "" }

private struct Failing: FrameProvider, ModelClient {
    let error: any Error
    func frame(_ document: Document, at time: Ticks, maxDimension: Int) async throws -> FrameImage { throw error }
    func send(_ request: ModelRequest) async throws -> ModelResponse { throw error }
}

@Suite struct ErrorReceiptTests {
    /// 出了 `error`，回执里关于它的话是 `sentence`；命令工具在前后补 `before`、`after`。
    struct Case: Sendable {
        let error: any Error, sentence: String
        var before = "", after = ""
    }

    private static let own = [
        Case(error: KernelError.invalid("没有片段 c9"), sentence: "命令不合法：没有片段 c9", after: unchanged),
        Case(error: KernelError.unknownCommand("cut"), sentence: "没有登记的命令：cut", after: unchanged),
        Case(error: KernelError.draftFull(steps: 500), sentence: "命令不合法：这份草稿已经 500 步，先交上去再开新的",
             after: unchanged + DraftTools.whenFull),
        Case(error: KernelError.needsReopen, sentence: "内存中的文档已不可信，请重新打开工程"),
        Case(error: TestError(still), sentence: still),
        Case(error: ModelError.missingKey, sentence: "没有模型服务的密钥：请先在设置里填好"),
    ]

    private static let foreign = [
        Case(error: KernelError.sqlite(code: SQLITE_FULL | 1 << 8, message: secret), sentence: "磁盘满了，没做成；请用户腾出空间，再试一次", before: noWrite),
        Case(error: KernelError.sqlite(code: SQLITE_CANTOPEN, message: secret), sentence: "读写出错" + next, before: noWrite),
        Case(error: KernelError.io("打不开「\(secret)」：Permission denied"), sentence: "读写出错" + next),
        Case(error: KernelError.corrupt("作品「\(secret)」打不开"), sentence: "作品库里的内容对不上" + next),
        Case(error: NSError(domain: "某个框架", code: 5, userInfo: [NSFilePathErrorKey: secret]), sentence: "系统报错" + next),
        Case(error: CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: secret]), sentence: "系统报错" + next),
        Case(error: POSIXError(.EIO, userInfo: [NSFilePathErrorKey: secret]), sentence: "系统报错" + next),
    ]

    /// 命令、自己拼前缀的组合工具、只有总兜底的工具各出一次 `c` 这个错：三份回执和本机日志。
    private func receipts(_ c: Case) async throws -> (command: String, composite: String, plain: String, log: [String]) {
        let probe = ProbeEndpoint(engine: try await Rig(start: false).endpoint), log = Calls()
        probe.beforePerform { _ in throw c.error }
        let tools = AgentTools(endpoint: probe, media: MediaHooks(frames: Failing(error: c.error), importer: FakeImporter()))
        return await AgentTools.$log.withValue({ log.add($0) }) {
            (said(await tools.call("insert_clip", arguments: insertArgs("c1"), actor: agent)),
             said(await tools.call("import_media", arguments: ["path": "/片/b.mov"], actor: agent)),
             said(await tools.call("read_frame", arguments: ["at": 0], actor: agent)), log.list)
        }
    }

    @Test(arguments: own) func ourOwnWordsAreNotTouched(_ c: Case) async throws {
        let r = try await receipts(c), hint = c.after.hasSuffix(DraftTools.whenFull) ? "。" + DraftTools.whenFull : ""
        #expect(r == (c.sentence + c.after, noImport + c.sentence + hint, c.sentence, []))
    }

    @Test(arguments: foreign) func foreignErrorsStayOnThisMac(_ c: Case) async throws {
        let r = try await receipts(c), log = Calls()
        #expect((r.command, r.composite, r.plain) == (c.before + c.sentence, noImport + c.sentence, c.sentence))
        #expect(r.log.count == 3 && r.log.allSatisfy { $0.contains(secret) }, "\(r.log)")
        // 自己写日志的调用方照旧有原文。
        let assistant = Assistant(model: Failing(error: c.error), tools: try await Rig(start: false).tools, consent: Gate(allow: []),
                                  log: { log.add($0) })
        await #expect(throws: (any Error).self) { try await assistant.send("你好") }
        #expect(log.list.last?.contains(secret) == true)
    }

    /// 真的写锁冲突：另一条连接占着写事务（内核等约 5 秒才放弃）。
    @Test(arguments: ["insert_clip", "delete_words"]) func aLockedLibraryIsNotQuoted(_ tool: String) async throws {
        let rig = try await Rig(start: false), half = second / 2, log = Calls()
        let words = [0, second, 2 * second].map { SourceTranscript.Word(text: "字", start: $0, end: $0 + half, confidence: 0.9, trusted: true) }
        rig.media.transcripts = FakeTranscripts(["0000000000000000": .ready(SourceTranscript(
            words: words, sentences: [.init(text: "字字字", words: 0..<3)], silences: words.map { $0.end..<$0.end + half }))])
        _ = try await rig.endpoint.perform(name: "insert_clip", params: JSONValue.object(insertArgs("c1", length: 3 * second)).data, actor: "user")
        let basis = try #require(await rig.tools.call("read_transcript", arguments: [:], actor: agent)?.structured?["basis"])
        var other: OpaquePointer?
        defer { sqlite3_close(other) }
        try #require(sqlite3_open(rig.dbPath, &other) == SQLITE_OK && sqlite3_exec(other, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK)
        let args = tool == "insert_clip" ? insertArgs("c2", start: 5 * second) : ["refs": ["c1#1"], "basis": basis]
        let text = said(await AgentTools.$log.withValue({ log.add($0) }) { await rig.tools.call(tool, arguments: args, actor: agent) })
        #expect(text == (tool == "insert_clip" ? noWrite : "这次什么都没删，草稿不变：") + "读写出错" + next)
        #expect(log.list == ["工具没做成：SQLite 5：database is locked"])
        #expect(await rig.endpoint.openDraft(of: agent) == nil)
    }
}
