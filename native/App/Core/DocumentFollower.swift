// 编辑页跟着工程刷新：订阅内核的变更流（`Engine.changes()`，K-12）。主线每提交一次就报一次：界面自己的命令、
// 撤销重做、导入，外接 Agent 的建议并进来（包括拿着前台令牌时排队、松手后才并进来的）。界面不再各管各的刷新。
//
// - 慢了内核会把几次并成一次（只留最新），这里照样只追最新，不积压（不变量第 1 条）。
// - 每次顺带拷出素材表（只有素材，文档副本当场放掉），编辑页拿它和素材栏正显示的比：加了、删了、换了文件
//   （relink_asset）才重读素材栏。重读要在门上核对每个文件，不能每剪一刀都来一遍。
// - 关工程时流结束，跟随也就结束；编辑页离开时取消任务，流随之注销。
// - 草稿另有一条流（`Engine.draftChanges()`）：Agent 提交建议、采用、丢弃、过期、rebase 都不一定进主线，
//   审阅条靠它重取待审的建议（`startDrafts`），和主线的跟随并排。
import Foundation
import Kernel

enum DocumentFollower {
    struct Update: Equatable, Sendable {
        let change: EngineChange
        /// 这次提交之后工程里的素材，按 id。
        let assets: [String: Asset]
    }

    /// 开始跟。流在返回前就订好了：之后的提交一条不漏，调用方随后再取第一份文档也不会漏掉中间那一下。
    static func start(_ engine: Engine, onUpdate: @escaping @MainActor @Sendable (Update) -> Void) -> Task<Void, Never> {
        let stream = engine.changes()
        return Task.detached {
            for await change in stream {
                let update = Update(change: change, assets: await assets(engine))
                await onUpdate(update)
            }
        }
    }

    private static func assets(_ engine: Engine) async -> [String: Asset] {
        await engine.document().assets
    }

    /// 审阅条是否重取由内核 `DraftChanges.touched` 决定。
    static func reviewChanged(_ c: DraftChanges) -> Bool {
        guard let drafts = c.touched else { return true }
        return !drafts.isEmpty
    }

    /// 跟草稿事件流，审阅条要重取时报。流在返回前就订好了。
    static func startDrafts(_ engine: Engine, onChange: @escaping @MainActor @Sendable () -> Void) -> Task<Void, Never> {
        let stream = engine.draftChanges()
        return Task.detached {
            for await c in stream where reviewChanged(c) { await onChange() }
        }
    }

    /// 这次提交预览要不要重组：时间线变了（波及的时间段不空），或者算不出（换了素材文件）。只登记、去掉素材，
    /// 开关设置（比如自动采用）的时间段是空的，成片的样子没变，不重组（重组时预览暂时没有画面）。
    static func redraws(_ change: EngineChange) -> Bool {
        change.range.map { !$0.isEmpty } ?? true
    }
}

/// 素材栏该显示哪一份素材表。核对原文件是异步的，核对途中素材表可能又变了（导入后马上撤销）：以变更流报来的
/// 最新一份为准，核对完的清单跟它对不上就是过时的，丢掉，等更新的那次核对。每次变化都会再报一次，所以总会
/// 收敛到最新的那份。
struct AssetListing: Equatable {
    private(set) var wanted: [String: Asset]?

    /// 变更流报来一份：跟要显示的不一样，就要重新核对。
    mutating func changed(to assets: [String: Asset]) -> Bool {
        guard assets != wanted else { return false }
        wanted = assets
        return true
    }

    /// 一次核对做完了，核的是 `assets`：能不能上屏。还没报过（刚打开）时第一份就算。
    mutating func finished(_ assets: [String: Asset]) -> Bool {
        if let wanted, wanted != assets { return false }
        wanted = assets
        return true
    }
}
