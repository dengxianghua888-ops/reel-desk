// 封面帧（回首页、从编辑页直接退出时存）：按文档直接取播放头那一帧（媒体线的 FrameGrabber，不挂播放器）。
// 不用预览上正显示的画面：文档刚变、预览正在重组时暂时没有画面，这时退出就存不上（第 6 条，不靠时机）。
// 取帧最多等 `timeout`：退出要等封面写完，不能被一次卡住的取帧拖住不退。超时就当没取到：旧封面留着不动（写
// 是整份写好再换上，不会写半截），照常退出。
// 存封面排队（`CoverSaves`）：同一个作品按请求的先后写，退出时等还没写完的（包括回首页时开始存的）。
import Foundation
import Kernel
import Media

enum CoverFrame {
    static let maxDimension = 960
    static let timeout: Duration = .seconds(5)
    /// 按文档取 `at` 处的一帧，编码好。
    typealias Grab = @Sendable (Document, Ticks) async throws -> Data

    struct DeadlineClock: Sendable {
        let now: @Sendable () -> ContinuousClock.Instant
        let sleepUntil: @Sendable (ContinuousClock.Instant) async throws -> Void

        static let continuous = Self(now: { ContinuousClock.now },
                                     sleepUntil: { try await ContinuousClock().sleep(until: $0) })
    }

    /// 用媒体线的 FrameGrabber 取：JPEG，长边不过 `maxDimension`。
    static func grab(_ grabber: FrameGrabber) -> Grab {
        { doc, at in try await grabber.frame(doc, at: at, maxDimension: maxDimension, format: .jpeg(quality: 0.8)).data }
    }

    /// `engine` 的文档在 `at` 处的一帧。时间线是空的、取不出来、过了 `timeout` 还没取到为 nil（封面不是工程
    /// 内容，存不上不影响作品）。超时就不等了，取帧那一路随之取消；帧先到了，计时也随之取消。
    static func take(_ engine: Engine, at: Ticks, timeout: Duration = timeout,
                     clock: DeadlineClock = .continuous, grab: @escaping Grab) async -> Data? {
        let doc = await engine.document()
        let deadline = clock.now().advanced(by: timeout)
        return await withCheckedContinuation { continuation in
            let result = CoverFrameResult(continuation, deadline: deadline, now: clock.now)
            let work = Task.detached {
                let jpeg = try? await grab(doc, at)
                return result.submit(jpeg)
            }
            let timer = Task.detached {
                do {
                    try await clock.sleepUntil(deadline)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                result.expire { work.cancel() }
            }
            Task.detached {
                if await work.value { timer.cancel() }
            }
        }
    }

    /// 把取到的封面写进作品目录（`cover.jpg`，整份写好再换上），记进作品库。没取到（nil）什么都不动，旧封面
    /// 留着。返回写了没有。
    @discardableResult
    static func write(_ jpeg: Data?, id: String, in lib: Library) throws -> Bool {
        guard let jpeg else { return false }
        let url = URL(fileURLWithPath: lib.projectDirectory(id)).appendingPathComponent("cover.jpg")
        try jpeg.write(to: url, options: .atomic)
        try lib.setCover(id, path: url.path)
        return true
    }
}

/// 存封面的队：同一个作品后一次排在前一次后面写（回首页、又打开、又回首页，前一次的帧晚取到也盖不掉后一次
/// 的）；`pending` 给退出时等。取帧、写都不经主队列（退出时主队列可能排不上）。在主线程上排。
@MainActor
final class CoverSaves<Value: Sendable> {
    private var last: [String: Task<Value?, Never>] = [:]

    /// 排一次：等这个作品前一次写完，再等这一帧；取到了才 `write`。回这一次的任务（没取到、没写成为 nil）。
    func enqueue(_ id: String, jpeg: Task<Data?, Never>,
                 write: @escaping @Sendable (Data) async -> Value?) -> Task<Value?, Never> {
        let previous = last[id]
        let task = Task.detached { () -> Value? in
            _ = await previous?.value
            guard let data = await jpeg.value else { return nil }
            return await write(data)
        }
        last[id] = task
        Task { @MainActor [weak self] in
            _ = await task.value
            if self?.last[id] == task { self?.last[id] = nil }
        }
        return task
    }

    /// 还没写完的（每个作品最后排的那次，它在前一次后面）。
    var pending: [Task<Void, Never>] { last.values.map { task in Task.detached { _ = await task.value } } }
}

/// 一次取帧只提交一个结果。即使计时任务还没获调度，提交时已经到期的帧也会被丢弃。
final class CoverFrameResult: @unchecked Sendable {
    private let lock = NSLock()
    private let deadline: ContinuousClock.Instant
    private let now: @Sendable () -> ContinuousClock.Instant
    private var waiting: CheckedContinuation<Data?, Never>?

    init(_ waiting: CheckedContinuation<Data?, Never>, deadline: ContinuousClock.Instant,
         now: @escaping @Sendable () -> ContinuousClock.Instant) {
        self.waiting = waiting
        self.deadline = deadline
        self.now = now
    }

    func submit(_ jpeg: Data?) -> Bool {
        lock.withLock {
            guard let waiting else { return false }
            let value = now() < deadline ? jpeg : nil
            self.waiting = nil
            waiting.resume(returning: value)
            return true
        }
    }

    func expire(cancel: () -> Void) {
        // 先交结果再取消，取消处理器可能立即执行，不能让它参与结果竞争或占着锁。
        if submit(nil) { cancel() }
    }
}
