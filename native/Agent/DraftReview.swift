// 一个打开的作品共用一份等待状态，MCP 和应用内助手按执行者找最近提交的建议。
import Foundation
import Kernel

public final class DraftReview: @unchecked Sendable {
    let endpoint: any CommandEndpoint
    private let read: @Sendable (Int64) async throws -> DraftView?
    private let sleep: @Sendable (Duration) async throws -> Void
    private let lock = NSLock()
    private var watch: DraftWatch?
    private var stopped = false
    private var latest: [String: Int64] = [:]

    public convenience init(_ endpoint: any CommandEndpoint) {
        self.init(endpoint, read: { try await endpoint.draft($0) })
    }

    init(_ endpoint: any CommandEndpoint, watch: DraftWatch? = nil,
         sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
         read: @escaping @Sendable (Int64) async throws -> DraftView?) {
        self.endpoint = endpoint
        self.watch = watch
        self.sleep = sleep
        self.read = read
    }

    func remember(_ draft: Int64, actor: String) {
        // 重发旧回执不能把最近提交的草稿往回挪。
        lock.withLock { latest[actor] = max(latest[actor] ?? 0, draft) }
    }

    public func stop() {
        let current = lock.withLock {
            stopped = true
            return watch
        }
        current?.stop()
    }

    func wait(draft: Int64?, actor: String, timeout: Duration) async throws -> ToolResult {
        let cancelled = ToolResult.ok(["status": "cancelled", "message": "已取消"])
        guard !Task.isCancelled else { return cancelled }
        guard let id = draft ?? lock.withLock({ latest[actor] }) else {
            return .failure("这次打开作品后没有提交过建议，请给 draft 或先调 propose")
        }
        let active = lock.withLock {
            guard !stopped else { return nil as DraftWatch? }
            if watch == nil { watch = DraftWatch(endpoint) }
            return watch
        }
        guard let active else { return cancelled }
        let (wakes, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let listening = active.listen(onStop: { signal.finish() }) { event in
            if event.covers(id) { signal.yield(()) }
        }
        defer { listening.cancel(); signal.finish() }

        func isCancelled() -> Bool {
            Task.isCancelled || lock.withLock { stopped } || active.isStopped
        }

        func status() async throws -> ToolResult? {
            guard !isCancelled() else { return cancelled }
            let view: DraftView?
            do {
                view = try await read(id)
            } catch {
                if isCancelled() { return cancelled }
                throw error
            }
            if isCancelled() { return cancelled }
            guard let view, view.actor == actor else { return .failure("没有你提交的草稿 \(id)") }
            switch view.status {
            case .adopted: return .ok(["draft": .int(id), "status": "adopted", "seq": .int(view.adoptedSeq)])
            case .discarded: return .ok(["draft": .int(id), "status": "discarded"])
            case _ where !view.conflicts.isEmpty: return .ok(["draft": .int(id), "status": "stale"])
            case .open: return .failure("草稿 \(id) 还没提交，请先调 propose")
            case .pending: return nil
            }
        }

        // 先登记再读，期间来的事件留一个唤醒信号。
        if let result = try await status() { return result }
        let deadline = Task {
            do {
                try await sleep(timeout)
                try Task.checkCancellation()
                signal.finish()
            } catch {}
        }
        defer { deadline.cancel() }
        for await _ in wakes {
            if let result = try await status() { return result }
        }
        // 期限只限制等通知的时间。草稿可能已经落盘，通知还在路上。
        if let result = try await status() { return result }
        return .ok(["draft": .int(id), "status": "pending", "message": "还没定"])
    }
}
