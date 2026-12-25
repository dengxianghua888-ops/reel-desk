// 撤销、重做栈顶：给界面的「撤销：分割片段」、审阅条和 Agent。
//
// - 栈一变（执行能撤销的命令、撤销、重做、打开工程）就在这里换好，放在内存里；读不查库。
// - 算一个新栈顶只读那一行日志：普通命令看命令名；撤销、重做看参数里的 `command`（新写的都记着原命令名）。
//   旧日志里的撤销、重做没有 `command`，才顺着 `of` 往回找。所以同一步来回撤销、重做多少次，重开后
//   算栈顶都只读一行（旧日志除外）。
import Foundation

/// 撤销（重做）栈顶：撤销会反转哪条日志、那一步原本是什么命令。按钮提示写「撤销：\(action)」。
public struct StackTop: Equatable, Sendable {
    /// 日志序号。
    public let seq: Int64
    /// 那一步原本的命令名：撤销过又重做的也还原成原命令（split_clip、adopt_draft……）。
    public let command: String
    /// 中文动作名（「分割片段」），来自命令清单（`CommandRegistry.action`）。
    public let action: String
}

/// 撤销、重做那条日志的参数：反转的是第几条；那一步原本是什么命令（新写的都记；旧日志里没有）。
struct ReverseParams: Codable {
    var of: Int64
    var command: String?
}

/// `Store` 的两个栈顶，和 Store 共用连接、同一条串行队列。
final class StackTops {
    private(set) var undo: StackTop?
    private(set) var redo: StackTop?
    /// 算栈顶时读了几行日志（测试核对用）。
    private(set) var reads = 0
    private let lookup: Statement
    private let registry: CommandRegistry

    init(db: Connection, registry: CommandRegistry, history: History) throws {
        lookup = try db.prepare("SELECT name, params FROM journal WHERE seq = ?")
        self.registry = registry
        undo = try top(history.undo)
        redo = try top(history.redo)
    }

    /// 刚执行了一条能撤销的命令：它是撤销栈顶，重做栈清空。
    func performed(seq: Int64, command: String) {
        undo = make(seq, command)
        redo = nil
    }

    /// 定了撤销底线：重做栈清空，撤销栈不动。
    func clearRedo() { redo = nil }

    /// 刚撤销（`undo` 为真）或重做了 `current`，写成第 `seq` 条：它进了另一个栈，弹出的这边露出 `below`。
    func reversed(undo isUndo: Bool, seq: Int64, current: StackTop, below: StackTop?) {
        let moved = make(seq, current.command)
        (undo, redo) = isUndo ? (below, moved) : (moved, below)
    }

    /// 第 `seq` 条日志作为栈顶；0 是空栈。
    func top(_ seq: Int64) throws -> StackTop? {
        var at = seq
        while at > 0 {
            lookup.reset()
            defer { lookup.reset() }
            try lookup.bind(1, at)
            reads += 1
            guard try lookup.step() else { throw KernelError.corrupt("日志里没有第 \(at) 条") }
            let name = lookup.text(0) ?? ""
            guard name == "undo" || name == "redo" else { return make(seq, name) }
            let params = try Store.decode(ReverseParams.self, lookup.data(1), what: "第 \(at) 条的参数")
            if let command = params.command { return make(seq, command) }
            at = params.of  // 旧日志：顺着往回找原命令
        }
        return nil
    }

    func finalize() { lookup.finalize() }

    private func make(_ seq: Int64, _ command: String) -> StackTop {
        StackTop(seq: seq, command: command, action: registry.action(command) ?? command)
    }
}
