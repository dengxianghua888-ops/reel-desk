// 请求键（S10「同一请求发两次只执行一次」）：改工程、改草稿的调用可以带一个请求键 `requestKey`。内核把
// （执行者，键）和那一步写进同一个事务；同一个执行者再拿这个键来，不再执行，原样回上次的回执并标上
// `duplicate`。外接 Agent 用工具参数 request_key，应用内助手用 tool_use id。
//
// - 带键的有：perform、undo、redo，草稿的 performInDraft、undoInDraft、redoInDraft、propose、adoptDraft（含选版）、discardDraft。
// - 表 request 和日志在同一个库，主键（actor, key）：查键走主键，代价不随历史线性涨（不变量第 1 条）。
// - 和那一步同一个事务落盘（第 5 条）：主线经 `Store.commit` 的 alongside，草稿在 `Drafts.write` 里。所以断线
//   重连、提交后回执还没发出去进程就没了，重开后用同一个键重发都认得出。
// - 同一个键换了地方（主线、草稿、工具）、命令、工具名或参数：抛 `.invalid`，什么都不做。认法是原样存一份「地方、命令名、
//   规范参数」的文本逐字比（内核只依赖标准库、Foundation 和 SQLite，不引哈希库；原文比也不怕碰撞）。两个执行者的
//   键互不相干。
// - 只记做成了的：命令不合法、没写进去的不记，修好参数用同一个键还能做成。没得撤、没得重做（回 nil）也记：
//   重发照样回 nil，不会撤掉后来的一步。
// - 主线记序号，回执从日志按主键取。草稿记草稿号和整份回执（采用、丢弃以后 draft_step 就删了），重发时另带
//   草稿现在的状态。提交记结果：待审只记草稿号；当场自动采用的，采用那个事务把 adopt_draft 的序号补进同一
//   行；有冲突的存冲突。
// - 表随带键的调用一直长（一行几百字节，主要是参数），不清理（主推 12-10 定）。旧库打开时补建这张表，不升格式号：旧版
//   程序不认它，也不会碰它。
import Foundation

/// 组合工具的身份和附加回执。arguments 是去掉请求键后按键排序的 JSON；extra 由工具解释。
public struct ToolRequest: Sendable {
    public let key: String?
    public let tool, arguments: String
    public var extra: String?

    public init(key: String?, tool: String, arguments: String) {
        self.key = key
        self.tool = tool
        self.arguments = arguments
    }

    func mark(actor: String) throws -> RequestLog.Mark? {
        try RequestLog.Mark(actor: actor, key: key, .tool, tool, params: arguments)
    }
}

final class RequestLog {
    /// 键最长多少个字符。
    static let maxKeyLength = 200

    enum Scope: String {
        case journal, draft, tool
    }

    /// 这次调用的（执行者，键）和它要做的事：「地方、命令名、规范参数」的文本。
    struct Mark {
        let actor: String
        let key: String
        let command: String

        /// 没带键为 nil；键是空的或太长抛 `.invalid`。
        init?(actor: String, key: String?, _ scope: Scope, _ name: String, params: String = "") throws {
            guard let key else { return nil }
            guard !key.isEmpty, key.count <= RequestLog.maxKeyLength else {
                throw KernelError.invalid("请求键不能是空的，也不能超过 \(RequestLog.maxKeyLength) 个字")
            }
            self.actor = actor
            self.key = key
            command = "\(scope.rawValue)\n\(name)\n\(params)"
        }
    }

    /// 上次这个键做成了什么。主线的有 seq；草稿的有 draft，改草稿的回执、提交时的冲突在 receipt 里。
    /// 都为空是回了 nil 的撤销、重做。
    struct Seen {
        let seq: Int64?
        let draft: Int64?
        let receipt: String?
    }

    private let find: Statement
    private let save: Statement
    private let diff: Statement

    /// 和 Store 共用连接。表不在就建（新库、这一版之前的旧库都走这里）。
    init(db: Connection) throws {
        try db.exec("""
            CREATE TABLE IF NOT EXISTS request(
              actor TEXT NOT NULL, key TEXT NOT NULL, command TEXT NOT NULL, seq INTEGER, draft INTEGER,
              receipt TEXT, at INTEGER NOT NULL, PRIMARY KEY (actor, key)) WITHOUT ROWID;
            """)
        find = try db.prepare("SELECT command, seq, draft, receipt FROM request WHERE actor = ? AND key = ?")
        save = try db.prepare("INSERT OR REPLACE INTO request(actor, key, command, seq, draft, receipt, at) "
                              + "VALUES (?, ?, ?, ?, ?, ?, ?)")
        diff = try db.prepare("SELECT diff FROM journal WHERE seq = ?")
    }

    /// 这个键上次做成了什么；没见过为 nil。上次做的是别的事：抛 `.invalid`。
    func seen(_ mark: Mark?) throws -> Seen? {
        guard let mark else { return nil }
        defer { find.reset() }
        try find.bind(1, mark.actor)
        try find.bind(2, mark.key)
        guard try find.step() else { return nil }
        let draft = find.isNull(2) ? nil : find.int64(2)
        let command = find.text(0)
        // #235 的带键丢弃只接受显式草稿号。按主键兼容旧回执，新写入一律用 tool。
        guard command?.utf8.elementsEqual(mark.command.utf8) == true || draft.map({
            command == "draft\ndiscard\n\($0)" && mark.command == "tool\ndiscard_draft\n{\"draft\":\($0)}"
        }) == true else {
            throw KernelError.invalid("请求键「\(mark.key)」上次用在了别的命令或参数上，这次没有执行：换一个键")
        }
        return Seen(seq: find.isNull(1) ? nil : find.int64(1), draft: draft, receipt: find.text(3))
    }

    /// 记下这个键做成了什么；没带键什么都不做。在调用方的事务里，不在事务里就自成一个。同一个键再记是改写：
    /// 当场自动采用时，提交那一步先记待审，采用那一步再补上序号。
    func note(_ mark: Mark?, seq: Int64? = nil, draft: Int64? = nil, receipt: String? = nil) throws {
        guard let mark else { return }
        defer { save.reset() }
        try save.bind(1, mark.actor)
        try save.bind(2, mark.key)
        try save.bind(3, mark.command)
        if let seq { try save.bind(4, seq) } else { try save.bindNull(4) }
        if let draft { try save.bind(5, draft) } else { try save.bindNull(5) }
        if let receipt { try save.bind(6, receipt) } else { try save.bindNull(6) }
        try save.bind(7, Store.nowMillis())
        _ = try save.step()
    }

    /// 给 `Store.commit` 的 alongside：日志那一行和这个键同一个事务落盘。没带键为 nil。
    func alongside(_ mark: Mark?) -> ((Connection, Int64) throws -> Void)? {
        guard let mark else { return nil }
        return { [self] _, seq in try note(mark, seq: seq) }
    }

    /// 主线第 `seq` 条的回执，从日志按主键取。
    func receipt(_ seq: Int64, duplicate: Bool) throws -> Receipt {
        defer { diff.reset() }
        try diff.bind(1, seq)
        guard try diff.step(), let text = diff.text(0) else {
            throw KernelError.corrupt("请求键记着第 \(seq) 条日志，日志里没有")
        }
        return Receipt(seq: seq, diff: text, duplicate: duplicate)
    }

    func finalize() {
        find.finalize()
        save.finalize()
        diff.finalize()
    }
}

/// 改草稿的回执存进 request 表的那份（草稿号在 draft 列；状态重发时现查）。
private struct StoredDraftReceipt: Codable {
    let steps: Int
    let baseline: Int64
    let diff: String
    let extra: String?
}

extension DraftReceipt {
    func stored() throws -> String {
        try CanonicalJSON.string(StoredDraftReceipt(steps: steps, baseline: baseline, diff: diff, extra: extra))
    }

    /// 上次那份回执，标上重发和草稿现在的状态；上次回的是 nil 时为 nil。
    static func replayed(_ seen: RequestLog.Seen, status: (Int64) throws -> DraftStatus) throws -> DraftReceipt? {
        guard let id = seen.draft, let text = seen.receipt else { return nil }
        let s = try JSONDecoder().decode(StoredDraftReceipt.self, from: Data(text.utf8))
        return DraftReceipt(draft: id, steps: s.steps, baseline: s.baseline, diff: s.diff, duplicate: true,
                            draftStatus: try status(id), extra: s.extra)
    }
}
