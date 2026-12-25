// 导出要拿着某一刻的文档跑很久。拿到快照后马上 detached() 成一份不和内核共用存储的，再放掉快照（Engine.document()
// 注释里的用法）。不这样的话，导出期间界面或 Agent 再编辑一次，内核就得把整份文档复制一遍（不变量第 1 条）。
// 复制的代价由调用方的后台任务出，不在主线程：界面导出在 Task.detached 里调，Agent 导出在 MCP 请求的任务里调。
import Kernel

extension Engine {
    /// 导出用的文档：这一刻的、不和内核共用存储的一份。快照只活在这个函数里。
    @concurrent nonisolated func exportDocument() async -> Document {
        await document().detached()
    }
}
