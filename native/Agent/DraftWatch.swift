// 草稿事件（`CommandEndpoint.draftChanges()`）在 Agent 这边的唯一订阅：一个打开的作品一个 `DraftWatch`。
// 事件只决定什么时候重读，读还是原来那套（`draft(_:)`、`liveDrafts()`），不另起第二条路（不变量第 8 条）。
//
// - 要不要重读、重读哪些，按内核 `DraftChanges.touched` 一处判断（界面也用它）：刚开的草稿（opened）还在起草，
//   不用；提交、采用、丢弃、过期、rebase 要；慢了漏过事件（missed）一律全部重读。
// - 记忆账本、评审板、并排比都从这里收通知（`listen`），各自只重读用得到的那几份：账本收到就扫一遍
//   （`MemoryLedger.follow`），评审板算出哪几条意见的状态要重取（`ReviewBoard.touched(by:)`），并排比只重算
//   事件里的那几版（`Compare.refresh`）。组队交完以后，各版的状态就看并排比，不另订。
// - 订阅在 init 里就订好，之后的事件一条不漏。通知按登记先后一个一个发，前一个做完才发下一个；这期间来的
//   事件由内核按草稿并起来，最多留 64 条（再多标 missed），内存不随积压涨（第 1 条）。
// - `listen` 回一个 `Listening`，`cancel()` 以后不再收，`stop()` 停掉整个订阅。在回调里（同一批里排在前面的）
//   取消，排在后面的这一批就不调了。从别的线程取消，正好碰上这一批已经取出它、还没调，它还会收这一次：通知只是
//   叫人重读，多读一次无害，取消不用等分发。作品关了流就结束，换作品要给新作品另开一个。
import Foundation
import Kernel

/// 一批草稿事件之后要重读什么。
public struct DraftReread: Sendable, Equatable {
    /// 漏过事件：全部重读。
    public var all: Bool
    /// 要重读的草稿。
    public var drafts: Set<Int64>

    public init(all: Bool = false, drafts: Set<Int64> = []) {
        self.all = all
        self.drafts = drafts
    }

    public func covers(_ draft: Int64) -> Bool { all || drafts.contains(draft) }
}

public final class DraftWatch: @unchecked Sendable {
    public typealias Listener = @Sendable (DraftReread) async -> Void

    /// 收通知的凭据。`cancel()` 以后不再开始新的一批；从别的线程取消时，正在发的这一批可能还会调它一次。
    public struct Listening: Sendable {
        let end: @Sendable () -> Void
        public func cancel() { end() }
    }

    /// 这批事件要不要重读、重读哪些（内核的 `touched`）；不用重读时回 nil。
    public static func reread(_ c: DraftChanges) -> DraftReread? {
        guard let drafts = c.touched else { return DraftReread(all: true) }
        return drafts.isEmpty ? nil : DraftReread(drafts: drafts)
    }

    private let lock = NSLock()
    private var listeners: [(id: Int, body: Listener, onStop: @Sendable () -> Void)] = []
    private var lastID = 0
    private var stopped = false
    private var task: Task<Void, Never>?

    public init(_ endpoint: any CommandEndpoint) {
        let stream = endpoint.draftChanges()
        task = Task { [weak self] in
            for await batch in stream {
                guard let self else { return }
                guard let r = Self.reread(batch) else { continue }
                for id in lock.withLock({ listeners.map(\.id) }) {
                    // 每个现取：同一批里前面的回调刚取消的不再调；停掉以后不再拿着回调。
                    guard let body = lock.withLock({ listeners.first { $0.id == id }?.body }) else { continue }
                    await body(r)
                }
            }
            self?.finishListeners()
        }
    }

    deinit { task?.cancel() }

    var isStopped: Bool { lock.withLock { stopped } }

    public func listen(onStop: @escaping @Sendable () -> Void = {}, _ body: @escaping Listener) -> Listening {
        let id: Int? = lock.withLock {
            guard !stopped else { return nil }
            lastID += 1
            listeners.append((lastID, body, onStop))
            return lastID
        }
        guard let id else { onStop(); return Listening {} }
        return Listening { [weak self] in self?.remove(id) }
    }

    public func stop() {
        finishListeners()
        task?.cancel()
    }

    private func finishListeners() {
        let callbacks = lock.withLock {
            stopped = true
            let callbacks = listeners.map(\.onStop)
            listeners = []
            return callbacks
        }
        for callback in callbacks { callback() }
    }

    private func remove(_ id: Int) { lock.withLock { listeners.removeAll { $0.id == id } } }
}
