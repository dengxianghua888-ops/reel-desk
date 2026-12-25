// 碰磁盘上用户文件的活（读写作品库、核对和记录素材）都排到这里，主线程从不自己 open()/stat()。
//
// 为什么：应用经系统启动服务拉起（双击、程序坞、`open`）时，第一次读外接盘上的文件，系统会弹「想访问
// 可移除宗卷上的文件」的授权提示；没人答复之前，那次 open() 一直不返回（V1 实测）。放在主线程上就是整个
// 界面卡死。排到这里只让这条队列等着：界面照常能点；超过 `slowAfter` 秒还没回来，先回调 `onSlow`，界面
// 据此显示「等待访问磁盘」的横幅。卡住的系统调用没法取消，回来以后照常回调结果。
//
// 作品库和素材各用一条门：素材在外接盘上卡住时，首页、新建作品照常能用。
// 「慢」只决定界面显示什么，数据对不对不靠它（不变量第 6 条）。
import Foundation

final class FileGate: @unchecked Sendable {
    let slowAfter: TimeInterval
    private let queue: DispatchQueue
    private let callbackQueue: DispatchQueue
    private let lock = NSLock()
    private var running = 0

    /// `callbackQueue` 是回调所在的队列，界面用主队列；测试换成别的。
    init(label: String, slowAfter: TimeInterval = 1, callbackQueue: DispatchQueue = .main) {
        self.slowAfter = slowAfter
        self.callbackQueue = callbackQueue
        queue = DispatchQueue(label: "editing-agent.file-gate.\(label)", qos: .userInitiated)
    }

    /// 排队或正在做的活有几件（界面据此决定要不要继续显示等待）。
    var pending: Int {
        lock.lock(); defer { lock.unlock() }
        return running
    }

    /// 在门的队列上做 `work`。结果总会回调一次；超过 `slowAfter` 秒还没做完，先回调一次 `onSlow`。
    func run<T: Sendable>(_ work: @escaping @Sendable () throws -> T,
                          onSlow: (@Sendable () -> Void)? = nil,
                          completion: @escaping @Sendable (Result<T, Error>) -> Void) {
        let state = Flag()
        lock.lock(); running += 1; lock.unlock()
        if let onSlow {
            callbackQueue.asyncAfter(deadline: .now() + slowAfter) {
                if !state.isSet { onSlow() }
            }
        }
        queue.async { [self] in
            let result = Result { try work() }
            lock.lock(); running -= 1; lock.unlock()
            state.set()
            callbackQueue.async { completion(result) }
        }
    }

    /// 在门的队列上做 `work`，排在已有的活后面；做完直接在门的队列上交回结果，不经回调队列。退出时用：
    /// 那时主队列可能正被 AppKit 占着等退出的答复，经它回调就等于自己等自己。
    func value<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async -> Result<T, Error> {
        lock.withLock { running += 1 }
        return await withCheckedContinuation { cont in
            queue.async { [self] in
                let result = Result { try work() }
                lock.withLock { running -= 1 }
                cont.resume(returning: result)
            }
        }
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
        func set() { lock.lock(); value = true; lock.unlock() }
    }
}
