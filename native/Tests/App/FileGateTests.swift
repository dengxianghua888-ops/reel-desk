// 文件门：卡住的活只卡住门自己的队列，调用方马上返回；超时先报「慢」，回来后照常给结果。
// 用信号量模拟「系统授权提示没人答复，open() 不返回」。等待都有上限，不靠固定睡眠判断对错。
import Foundation
import Testing

private final class Log: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    let changed = DispatchSemaphore(value: 0)
    func add(_ s: String) { lock.lock(); items.append(s); lock.unlock(); changed.signal() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return items }
    /// 等到记下 `n` 条，最多 5 秒。
    func wait(count n: Int) -> Bool {
        while all.count < n { if changed.wait(timeout: .now() + 5) == .timedOut { return false } }
        return true
    }
}

@Suite struct FileGateTests {
    let callbacks = DispatchQueue(label: "测试回调")

    @Test func fastWorkReturnsItsValueWithoutSlowNotice() throws {
        let gate = FileGate(label: "快", slowAfter: 0.2, callbackQueue: callbacks)
        let log = Log()
        gate.run({ 42 }, onSlow: { log.add("慢") }, completion: { log.add("结果 \((try? $0.get()) ?? -1)") })
        #expect(log.wait(count: 1))
        // 「慢」的检查排在 0.2 秒后；排一个更晚的标记，它到了说明「慢」那次已经检查过并跳过了
        callbacks.asyncAfter(deadline: .now() + 0.3) { log.add("标记") }
        #expect(log.wait(count: 2))
        #expect(log.all == ["结果 42", "标记"])
        #expect(gate.pending == 0)
    }

    @Test func blockedWorkDoesNotBlockTheCallerAndReportsSlowFirst() throws {
        let gate = FileGate(label: "卡住", slowAfter: 0.1, callbackQueue: callbacks)
        let log = Log()
        let release = DispatchSemaphore(value: 0)
        let started = Date()
        gate.run({ () -> String in
            release.wait() // 像 open() 卡在授权提示上
            return "读到了"
        }, onSlow: { log.add("慢") }, completion: { log.add((try? $0.get()) ?? "失败") })
        #expect(Date().timeIntervalSince(started) < 0.05) // 调用方（界面）马上就回来了
        #expect(log.wait(count: 1))
        #expect(log.all == ["慢"])
        #expect(gate.pending == 1)
        release.signal()
        #expect(log.wait(count: 2))
        #expect(log.all == ["慢", "读到了"])
        #expect(gate.pending == 0)
    }

    @Test func otherGatesKeepWorkingWhileOneIsStuck() throws {
        let stuck = FileGate(label: "素材", slowAfter: 10, callbackQueue: callbacks)
        let library = FileGate(label: "作品库", slowAfter: 10, callbackQueue: callbacks)
        let log = Log()
        let release = DispatchSemaphore(value: 0)
        stuck.run({ release.wait() }, completion: { _ in log.add("素材") })
        library.run({ "列表" }, completion: { log.add((try? $0.get()) ?? "失败") })
        #expect(log.wait(count: 1))
        #expect(log.all == ["列表"])
        release.signal()
        #expect(log.wait(count: 2))
    }

    /// 退出时用的 `value`：回调队列被占着（像退出时的主队列）也能拿到结果，并且排在已有的活后面。
    @Test func valueAnswersEvenWhileTheCallbackQueueIsBusy() async throws {
        let busy = DispatchQueue(label: "占着的回调队列")
        let release = DispatchSemaphore(value: 0)
        busy.async { _ = release.wait(timeout: .now() + 5) }
        let gate = FileGate(label: "退出", callbackQueue: busy)
        let order = Log()
        gate.run({ order.add("先排的") }, completion: { _ in })
        let v = try await gate.value { () -> Int in order.add("后排的"); return 7 }.get()
        release.signal()
        #expect(v == 7)
        #expect(order.all == ["先排的", "后排的"])
    }

    @Test func errorsComeBackAsFailures() throws {
        let gate = FileGate(label: "出错", callbackQueue: callbacks)
        let log = Log()
        struct Unreadable: Error, CustomStringConvertible { var description: String { "读不了" } }
        gate.run({ () throws -> Int in throw Unreadable() }, completion: { r in
            if case .failure(let e) = r { log.add("\(e)") }
        })
        #expect(log.wait(count: 1))
        #expect(log.all == ["读不了"])
    }
}
