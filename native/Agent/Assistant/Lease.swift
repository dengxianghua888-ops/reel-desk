// 执行者租约：同一个工程上，同一个执行者同一时间只跑一个循环。
//
// 草稿按执行者开（每个执行者最多一个打开的）。两个会话或两块评审板同时用同一个执行者，改动就会写进同一个草稿。
// 所以下面这些开工前都先拿租约，第二个来拿就报「这个助手正在忙：<名字>」：
// - 角色助手的一条消息（`Assistant.send`）
// - 评审板的一次评审或试做（从丢残留草稿到提交建议，整段都拿着）
// - 生成助手定义
// 做完、出错或取消时放掉（defer；租约对象释放时也会放）。正确性不靠超时（不变量第 6 条）：没有过期时间，
// 只看谁拿着。
//
// 租约挂在 `AgentTools` 上，一个工程一份，用同一个 `AgentTools` 的都在一起算。
import Foundation

public final class ActorLeases: @unchecked Sendable {
    private let lock = NSLock()
    private var held: Set<String> = []

    public init() {}

    /// 拿执行者的租约；别人拿着就报 `AssistantError.actorBusy(name)`。`name` 是给用户看的助手名。
    public func acquire(_ actor: String, name: String) throws -> ActorLease {
        try lock.withLock {
            guard held.insert(actor).inserted else { throw AssistantError.actorBusy(name) }
        }
        return ActorLease(actor: actor, leases: self)
    }

    public func isHeld(_ actor: String) -> Bool { lock.withLock { held.contains(actor) } }

    fileprivate func drop(_ actor: String) { lock.withLock { _ = held.remove(actor) } }
}

public final class ActorLease: @unchecked Sendable {
    public let actor: String
    private let leases: ActorLeases
    private let lock = NSLock()
    private var released = false

    fileprivate init(actor: String, leases: ActorLeases) {
        self.actor = actor
        self.leases = leases
    }

    /// 放掉；放过再放没有作用。
    public func release() {
        let first = lock.withLock { () -> Bool in
            defer { released = true }
            return !released
        }
        if first { leases.drop(actor) }
    }

    /// 是不是还拿着（`leases` 是发这份租约的那一处）。
    func holds(_ actor: String, in leases: ActorLeases) -> Bool {
        self.actor == actor && self.leases === leases && lock.withLock { !released }
    }

    deinit { release() }
}
