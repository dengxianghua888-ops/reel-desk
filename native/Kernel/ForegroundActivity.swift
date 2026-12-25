// 前台占用计数：你在预览播放、拖动时间线、导出时，界面拿一个令牌，放掉时计数减一（推进计划第 94 行
// 「你拖动或播放时 Agent 排队」）。后台的事看它让路。
//
// - 进程里只有一处：`ForegroundActivity.shared`（StoreOptions 默认就是它）。界面拿令牌；内核的自动采用、
//   渲染缓存（M-5）、Agent 都订阅这一处，别各写一个（不变量第 8 条）。测试各建各的，互不干扰。
// - 只在内存里：强杀、重开后从 0 开始，不会有没放掉的旧占用把后台卡住。
// - `idle()` 等到计数回到 0：放掉最后一个令牌时直接唤醒等着的，不轮询、不靠定时器（不变量第 6 条）。
// - 令牌放掉几次都只减一次；界面忘了放、令牌被释放时自动放掉。
//
// 内核自己用它（下面的 Engine 扩展、Drafts.swift）：开着自动采用时，计数大于 0 期间提交的建议先排队
// （回 `.pending`），回到 0 后在引擎的队列上按提交顺序采用，每条照旧是一条 `adopt_draft`、一步撤销、发一次
// 变更（ChangeFeed.swift）。一轮只采用一条，然后排到引擎队列的末尾再来：这期间用户的命令照常插在中间，
// 不等整批；轮到时又被占了就接着等（#161 评审）。用户自己点的采用不排队。排队只在内存里：强杀后那几条留在
// 审阅条上待审，不丢也不自动并。
import Foundation

public final class ForegroundActivity: @unchecked Sendable {
    /// 进程里那一处。
    public static let shared = ForegroundActivity()

    private let lock = NSLock()
    private var held = 0
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    public init() {}

    /// 现在有几处占着前台。
    public var count: Int { lock.withLock { held } }

    /// 占一处前台。`what` 写在做什么（「预览播放」「拖动时间线」「导出」），只给调试看。
    public func begin(_ what: String) -> Token {
        lock.withLock { held += 1 }
        return Token(self, what)
    }

    /// 等到计数回到 0；现在就是 0 立刻返回。等的任务被取消时也返回。
    public func idle() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                let now = lock.withLock {
                    guard held > 0, !Task.isCancelled else { return true }
                    waiters[id] = c
                    return false
                }
                if now { c.resume() }
            }
        } onCancel: {
            lock.withLock { waiters.removeValue(forKey: id) }?.resume()
        }
    }

    private func end() {
        let woken: [CheckedContinuation<Void, Never>] = lock.withLock {
            held -= 1
            guard held == 0 else { return [] }
            defer { waiters = [:] }
            return Array(waiters.values)
        }
        for c in woken { c.resume() }
    }

    /// 占着前台的凭据。`release()` 或令牌被释放时计数减一，只减一次。
    public final class Token: @unchecked Sendable {
        public let what: String
        private let owner: ForegroundActivity
        private let lock = NSLock()
        private var released = false

        fileprivate init(_ owner: ForegroundActivity, _ what: String) {
            self.owner = owner
            self.what = what
        }

        public func release() {
            let first = lock.withLock {
                defer { released = true }
                return !released
            }
            if first { owner.end() }
        }

        deinit { release() }
    }
}

// MARK: - 自动采用排队

extension Engine {
    /// 排着队、等前台空下来再自动采用的建议，按提交顺序。
    public var autoAdoptQueue: [Int64] { drafts.queued }

    /// 等排着队的自动采用都并进工程；前台还占着就一直等到空下来。测试用；界面刷新订阅 `changes()`。
    public func waitForAutoAdopts() async {
        while let waiter = autoAdoptWaiter { await waiter.value }
    }

    /// 有排队的、还没在等，就起一个任务等前台空下来（空着就不等），再排到引擎队列的末尾采用下一条。
    func scheduleAutoAdopts() {
        guard !drafts.queued.isEmpty, autoAdoptWaiter == nil else { return }
        let foreground = foreground
        autoAdoptWaiter = Task { [weak self] in
            await foreground.idle()
            guard !Task.isCancelled else { return }
            await self?.adoptQueuedWhenIdle()
        }
    }

    private func adoptQueuedWhenIdle() {
        autoAdoptWaiter = nil
        // 醒来和轮到引擎之间又有人占了前台：接着等。
        if foreground.count > 0 { return scheduleAutoAdopts() }
        // 出错（库关了、坏了）就停下，剩下的留着待审；下次提交时再试。不在这里重排，免得空转。
        guard (try? drafts.adoptNextQueued()) != nil else { return }
        autoAdoptProbe?()
        scheduleAutoAdopts()  // 下一条排到队尾：已经排着的用户命令先做
    }
}
