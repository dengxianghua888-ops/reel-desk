// 顶栏的保存状态（11 S2）和「这一步是不是写不进去」的唯一判断。不依赖窗口，快测直接跑。
import Foundation
import Kernel

/// 一笔写落定时：写成了；写不进去（带横幅上那句话）；什么都没写（内核拒绝、没得撤、意图丢掉了）。
enum WriteResult: Equatable, Sendable { case saved, unsaved(String), untouched }

/// 命令链在后台记账，界面在主线程照着画，所以自己带锁。几笔重叠时以最后落定的一笔为准。
final class SaveStatus: @unchecked Sendable {
    private let lock = NSLock()
    private let after: @Sendable (DispatchWorkItem) -> Void
    private var pending = 0
    private var timer: DispatchWorkItem?
    private var slow = false
    private var reason: String?
    private var observer: (@Sendable (String?) -> Void)?

    /// `after` 过 300 毫秒做一件事；快测换成手动触发。
    init(after: @escaping @Sendable (DispatchWorkItem) -> Void = {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: $0)
    }) { self.after = after }

    /// 顶栏只有这三种字。红了就红到有一笔写成：正在导入时剪的一刀没存进去，也看得见。
    var title: String {
        lock.withLock { reason != nil ? UIText.saveFailed : slow ? UIText.saving : UIText.saved }
    }
    /// 保存失败的原因；最后落定的一笔写成了就是 nil。
    var failure: String? { lock.withLock { reason } }
    /// 还没落定的写有几笔。
    var writes: Int { lock.withLock { pending } }
    /// 是不是保存失败的横幅：调用方别再弹一条盖住它。不看是不是最近一笔，前一笔的调用方回来得晚也认得。
    static func explains(_ message: String) -> Bool { message.contains(UIText.notSavedMark) }
    /// 顶栏可能变了就调；刚落定的这一笔写不进去就带上横幅那句话，没有就是 nil。别回头读 `failure`：后一笔写成就清掉了。
    func observe(_ observer: @escaping @Sendable (String?) -> Void) { lock.withLock { self.observer = observer } }

    func begin() {
        let started: DispatchWorkItem? = lock.withLock {
            pending += 1
            guard pending == 1 else { return nil }
            timer = DispatchWorkItem { [weak self] in self?.tooSlow() }
            return timer
        }
        if let started { after(started) } // 超过 300 毫秒还没写完才显示「正在保存…」，免得闪
    }

    func end(_ result: WriteResult) {
        let tell = lock.withLock {
            pending -= 1
            if pending == 0 {
                timer?.cancel()
                slow = false
            }
            switch result {
            case .saved: reason = nil
            case .unsaved(let why): reason = why
            case .untouched: break
            }
            return observer
        }
        if case .unsaved(let why) = result { tell?(why) } else { tell?(nil) }
    }

    private func tooSlow() {
        let tell = lock.withLock {
            slow = pending > 0
            return observer
        }
        tell?(nil)
    }

    /// 写不进去：返回横幅上的话。内核拒绝（什么都没写）和不是内核报的错返回 nil。
    static func message(_ error: Error) -> String? {
        guard let error = error as? KernelError else { return nil }
        switch error {
        case .invalid, .unknownCommand, .draftFull: return nil
        case .sqlite(let code, _) where code & 0xff == 13: return UIText.diskFull // SQLITE_FULL
        case .sqlite, .io: return UIText.notSaved("\(error)")
        case .corrupt, .needsReopen: return UIText.notSavedReopen
        }
    }

    /// 一次导入算一笔：有一个文件写不进去就是失败；一个都没登记成、也不是写的问题，算什么都没写。
    static func result(of out: MediaImport.Outcome) -> WriteResult {
        if let why = out.failed.lazy.compactMap(\.unsaved).first { return .unsaved(why) }
        return out.imported.isEmpty ? .untouched : .saved
    }
}
