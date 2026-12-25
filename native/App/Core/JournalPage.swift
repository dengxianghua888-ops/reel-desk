import Combine
import Foundation
import Kernel

struct JournalRow: Identifiable, Sendable {
    let id: Int64
    let date: Date
    let source: String
    let action: String
    let detail: String
    let identifiers: String

    private struct Fields: Decodable {
        let of: Int64?
        let command, author, title, clip: String?
    }

    init(seq: Int64, at: Int64, actor: String, name: String, params: String, registry: CommandRegistry) {
        id = seq
        date = Date(timeIntervalSince1970: Double(at) / 1000)
        source = actor.hasPrefix("auto:") ? "自动采用" : Self.sourceName(actor)
        let fields = try? JSONDecoder().decode(Fields.self, from: Data(params.utf8))
        identifiers = [actor, name == "adopt_draft" ? fields?.author : nil].compactMap { $0 }.joined(separator: " · ")
        switch name {
        case "undo", "redo":
            let verb = name == "undo" ? UIText.undo : UIText.redo
            action = verb + (fields?.command.map { registry.action($0) ?? $0 } ?? "")
            detail = fields?.of.map { "关联第 \($0) 步" } ?? ""
        case "adopt_draft":
            let title = fields?.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            action = title.isEmpty ? "采用建议" : "采用「\(title)」"
            detail = fields?.author.map { "提出者 · \(Self.sourceName($0))" } ?? "提出者未记录"
        default:
            action = registry.action(name) ?? name
            detail = fields?.clip.map { "片段 · \($0)" } ?? ""
        }
    }

    private static func sourceName(_ actor: String) -> String {
        switch actor {
        case "user": "你"
        case "import": "导入"
        default: actor.hasPrefix("agent:") ? "Agent · \(ReviewItems.author(actor))" : ReviewItems.author(actor)
        }
    }
}

@MainActor
final class JournalPage: ObservableObject {
    private static let size: Int64 = 20
    private let head: @Sendable () async -> Int64
    private let read: @Sendable (Int64, Int) async throws -> [JournalRow]
    private(set) var pending: Task<Void, Never>?
    private var isOpen = false
    private var followingLatest = true
    private var horizon: Int64 = 0
    private var upper: Int64 = 0
    @Published private var observed: Int64 = 0
    @Published private(set) var rows: [JournalRow] = []
    @Published private(set) var loading = false
    @Published private(set) var failed = false

    var hasOlder: Bool { upper > Self.size }
    var hasNewer: Bool { upper < horizon }
    var hasUpdates: Bool { observed > horizon }

    init(head: @escaping @Sendable () async -> Int64,
         read: @escaping @Sendable (Int64, Int) async throws -> [JournalRow]) {
        self.head = head
        self.read = read
    }

    convenience init(engine: Engine) {
        self.init(head: { await engine.lastSeq }, read: { try await Self.readRows(engine, after: $0, limit: $1) })
    }

    private nonisolated static func readRows(_ engine: Engine, after: Int64, limit: Int) async throws -> [JournalRow] {
        let entries = try await engine.entries(after: after, limit: limit)
        return entries.map {
            JournalRow(seq: $0.seq, at: $0.at, actor: $0.actor, name: $0.name, params: $0.params, registry: engine.registry)
        }
    }

    func open() {
        isOpen = true
        followingLatest = true
        latest()
    }

    func close() {
        isOpen = false
        pending?.cancel()
        pending = nil
        rows = []
        horizon = 0
        upper = 0
        observed = 0
        loading = false
        failed = false
    }

    func changed(seq: Int64) {
        guard isOpen, seq > max(horizon, observed) else { return }
        observed = seq
        if !loading && !failed && followingLatest { latest() }
    }

    func older() { if hasOlder { load(upper: upper - Self.size) } }
    func newer() { if hasNewer { load(upper: upper + min(Self.size, horizon - upper)) } }
    func latest() { load(upper: nil) }

    /// 固定页沿用打开时的日志上界。只有回到最新才重取上界；完成前保留原页和游标。
    private func load(upper target: Int64?) {
        guard isOpen else { return }
        pending?.cancel()
        loading = true
        failed = false
        pending = Task { [weak self, head, read, horizon] in
            var snapshot = horizon
            if target == nil { snapshot = await head() }
            let end = target ?? snapshot
            let after = max(0, end - Self.size)
            guard !Task.isCancelled else { return }
            do {
                let page = end == 0 ? [] : try await read(after, Int(end - after))
                guard !Task.isCancelled, let self else { return }
                self.horizon = snapshot
                self.upper = end
                self.followingLatest = target == nil || (end == snapshot && !self.hasUpdates)
                self.rows = Array(page.reversed())
                self.loading = false
                self.pending = nil
                if self.followingLatest && self.hasUpdates { self.latest() }
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.loading = false
                self.failed = true
                self.pending = nil
            }
        }
    }
}
