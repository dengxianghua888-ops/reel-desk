// 撤销底线：一个作品「从这里开始算」的那一步。底线以下的步撤不掉，撤到底线就和没得撤一样（主推 12-10 决定 24）。
//
// - 谁设：建一个新作品、往里灌一串命令当起点的一方，灌完设一次。现在是导入旧作品（每个作品导完的最后一步，
//   执行者 import）；以后从模板新建、从工程包或创作包导入成新作品也用它。往已有作品里套模板不设，那一步要能撤。
//   执行者只认 user 和 import；agent:、auto: 拒绝，日志不变。
// - 记在哪：一条内核自用的命令 set_undo_floor（参数 reason，给人看的一句话），不能撤销，差异为空，不进 Agent 的
//   工具清单。底线就是这条日志的序号，和它同一个事务写进 meta 的 undo_floor（不变量第 5 条）；打开工程时读这一行，
//   不靠重放。已有日志的意义一条不变，「记录」里看得到这一步（第 4 条）。
// - 只往上抬：新的一条序号总比旧的大，又撤不掉。设的时候清掉重做栈：不然先撤几步、再设底线、再重做，会把底线
//   以下的步做回来，而且撤不掉。
// - 判断：撤销栈顶的序号大于底线才能撤，内存里比一次（O(1)）。到了底线 `canUndo` 为 false、`undoTop` 为 nil、
//   `undo` 回 nil，不抛错；`atUndoFloor` 和 `undoFloorReason()` 给界面写那句话。重做、草稿里的撤销不受影响：
//   草稿的基线总在底线之后。
// - 不升格式号（主推定的）：旧版程序按差异重放时不解码命令名，照常能打开，只是不认底线。
import Foundation

struct SetUndoFloor: EditCommand {
    static let name = "set_undo_floor"
    static let action = "定撤销底线"
    static let summary = "从这一步开始算：之前的步不能再撤销（导入旧作品、从模板新建作品时设），只有用户和导入能设"
    static var paramsSchema: String { Schema.text(Schema.object(["reason": Schema.string("给人看的一句话，比如「导入旧作品「名字」」")])) }
    static var undoable: Bool { false }
    /// 能设底线的执行者。
    static let actors: Set<String> = ["user", LegacyImport.actor]

    var reason: String

    func apply(to doc: inout Document) throws -> Diff {
        guard !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw KernelError.invalid("撤销底线要写一句原因")
        }
        return Diff()
    }
}
