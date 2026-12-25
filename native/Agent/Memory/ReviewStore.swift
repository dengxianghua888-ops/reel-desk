// 评审记录的存储：每块评审板一个文件，放在作品自己的目录里，<作品目录>/agent/reviews/<板 id>.json。
//
//   {"format": "editing-agent/review", "version": 1, "record": <ReviewRecord：板 id、评审助手、逐条意见（含试做的草稿 id）>}
//
// 不进工程库，也不进日志。作品目录从内核作品库取（`init(library:project:)`），不在 Agent 里拼。评审板每次加意见、
// 试做、忽略后整份写一遍（一块板几 KB），写法见 AtomicFile.swift。界面用 `all()` 列出这个作品的评审，用
// `ReviewBoard(record:…)` 接着用。
//
// 试做草稿的指针：<作品目录>/agent/reviews/drafts/<草稿 id>，内容是板 id。试做拿到草稿 id 就先写它、再存评审
// 记录，然后才提交。记忆账本扫描时按草稿 id 查规则（`rule(ofDraft:)`）：按指针只读那一块板，不读别的板，成本不随这个作品
// 的评审历史涨。规则只在板的记录里，指针只说在哪块板。指针不删：采用之后什么时候撤销都还要查。
import Foundation
import Kernel

public struct ReviewStore: Sendable {
    public static let format = "editing-agent/review"
    public static let version = 1

    public let workDirectory: String
    public var directory: String { workDirectory + "/agent/reviews" }

    public init(workDirectory: String) { self.workDirectory = workDirectory }

    /// 作品库里这个作品的目录。
    public init(library: Library, project id: String) { self.init(workDirectory: library.projectDirectory(id)) }

    public func save(_ record: ReviewRecord) throws {
        try Self.check(record.board)
        try Self.wrap { try AtomicFile.write(try AtomicFile.encode(File(record: record)), to: path(record.board)) }
    }

    /// 导入共享的时点文字，接收端使用新评审板和统一的匿名评审身份。
    public func saveSharedComments(_ comments: [(id: String, at: Ticks, end: Ticks?, text: String)]) throws {
        guard !comments.isEmpty else { return }
        let reviewer = AssistantDefinition(id: "shared-project", name: "共享评论", kind: .reviewer,
                                           summary: "", instructions: "", tools: [], scopes: [])
        let records = comments.map {
            ReviewComment(id: $0.id, at: $0.at, end: $0.end, observation: $0.text, rule: "", confidence: .medium, suggestion: "")
        }
        try save(ReviewRecord(board: "shared-project", reviewer: reviewer, comments: records))
    }

    public func load(board: String) throws -> ReviewRecord? {
        try Self.wrap {
            guard let (_, data) = try AtomicFile.read(path(board), format: Self.format, maxVersion: Self.version) else {
                return nil
            }
            return try AtomicFile.decode(File.self, data).record
        }
    }

    /// 这个作品的全部评审记录，按板 id。
    public func all() throws -> [ReviewRecord] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
        return try names.filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }.sorted()
            .compactMap { try load(board: String($0.dropLast(".json".count))) }
    }

    /// 记下试做草稿是哪块板的。
    public func point(draft: Int64, to board: String) throws {
        try Self.check(board)
        try Self.wrap { try AtomicFile.write(Data(board.utf8), to: pointer(draft)) }
    }

    /// 这个评审草稿依据哪条规则：按指针只读那一块板；查不到回 nil。
    ///
    /// 崩溃后补救：指针缺了（试做建了草稿、还没写指针就崩了）才把这个作品的评审记录全读一遍，只为找这一个草稿，
    /// 找到了把指针补上。正常路径不会走到这里。
    public func rule(ofDraft draft: Int64) throws -> String? {
        if let board = try? String(contentsOfFile: pointer(draft), encoding: .utf8) {
            return try load(board: board)?.comments.first { $0.drafts.contains(draft) }?.rule
        }
        for record in try all() {
            guard let c = record.comments.first(where: { $0.drafts.contains(draft) }) else { continue }
            try point(draft: draft, to: record.board)
            return c.rule
        }
        return nil
    }

    private func path(_ board: String) -> String { directory + "/" + board + ".json" }
    private func pointer(_ draft: Int64) -> String { directory + "/drafts/\(draft)" }

    private static func check(_ board: String) throws {
        guard !board.isEmpty, !board.contains("/"), !board.hasPrefix(".") else {
            throw MemoryError.io("评审板 id 不能当文件名：\(board)")
        }
    }

    private struct File: Codable {
        var format = ReviewStore.format
        var version = ReviewStore.version
        var record: ReviewRecord
    }

    private static func wrap<T>(_ body: () throws -> T) throws -> T {
        do { return try body() } catch let e as StoredFileError { throw MemoryError(e) }
    }
}
