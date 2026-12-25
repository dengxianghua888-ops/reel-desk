// 编辑页的命令链：界面发来的意图、撤销、重做、采用和丢掉建议，按收到的顺序一条接一条做，执行者都是 user。
//
// - 在后台任务上排，不占主线程：退出时主线程在 AppKit 等回话的循环里转，主队列排不上，命令链照样能做完；
//   关作品、退出前先 `drain()` 等它做完再关引擎，已经做出来的手势一条不丢（不变量第 5 条）。
// - 每条轮到时才按当前文档定位（`TimelineIntent.resolve`）：前面的命令挪过时间线，后面的照样落在对的片段上；
//   片段不在了就丢掉这一条。文档副本只在定位那一下用，执行命令时引擎外没人拿着它（#138 的写时复制边界）。
// - 做完（成没成）在后台调 `finished`，由调用方自己回主线程更新界面；命令链不等界面。
import Foundation
import Kernel

final class EditQueue: @unchecked Sendable {
    enum Outcome: Equatable, Sendable {
        case done
        /// 轮到时定位不上（片段不在了），没执行。
        case dropped(String)
        /// 内核拒绝或出错，没写进去。
        case failed(String)
        /// 做了，但没做全：采用了这一版，同一轮还有几版没丢掉（原因是给人看的一句话）。
        case partly(String)
    }

    let engine: Engine
    /// 经这条链的每一笔写都记在这里，顶栏照着画。
    let saves: SaveStatus
    private let lock = NSLock()
    private var tail: Task<Void, Never>?
    private var closed = false

    /// 一步的结果：回给调用方的，和记到顶栏的。
    typealias Step = (Outcome, WriteResult)

    init(engine: Engine, saves: SaveStatus = SaveStatus()) {
        self.engine = engine
        self.saves = saves
    }

    /// 一步没成：写不进去的换成横幅那句话、算保存失败；内核拒绝的照原样说（`why`），什么都没写。
    fileprivate static func failed(_ error: Error, _ why: String? = nil) -> Step {
        if let message = SaveStatus.message(error) { return (.failed(message), .unsaved(message)) }
        return (.failed(why ?? "\(error)"), .untouched)
    }

    /// 排一个意图。
    func enqueue(_ intent: TimelineIntent, finished: @escaping @Sendable (Outcome) -> Void) {
        append({ await Self.run(intent, on: $0) }, finished)
    }

    func enqueueStyleTrial(_ trial: StyleCardTrial) async -> Outcome {
        await withCheckedContinuation { done in
            append({ engine in
                do {
                    _ = try await engine.submitStyleTrial(trial)
                    return (.done, .saved)
                } catch {
                    return Self.failed(error, (error as? LocalizedError)?.errorDescription)
                }
            }, { done.resume(returning: $0) })
        }
    }

    /// 排一次撤销或重做。
    func enqueueUndo(redo: Bool, finished: @escaping @Sendable (Outcome) -> Void) {
        append({ engine in
            do {
                let receipt = redo ? try await engine.redo(actor: "user") : try await engine.undo(actor: "user")
                return (.done, receipt == nil ? .untouched : .saved)
            } catch {
                return Self.failed(error)
            }
        }, finished)
    }

    /// 采用或丢掉一份建议（执行者 user）。采用时内核核对基线，过期了采用不了：算 failed，原因写几处被改过。
    /// `round` 给了（组队的一版）：采用成了，再丢掉同一轮其余还开着的版本，也是 user；兄弟版轮到时现查，
    /// 中间自己丢了的不用再丢。采用不成就一版都不丢。还有没丢掉的算 partly。
    func enqueueReview(_ id: Int64, adopt: Bool, round: String? = nil, finished: @escaping @Sendable (Outcome) -> Void) {
        append({ engine in
            do {
                guard adopt else {
                    try await engine.discardDraft(id, actor: "user")
                    return (.done, .saved)
                }
                if case .conflicts(_, let c) = try await engine.adoptDraft(id, actor: "user") {
                    return (.failed(UIText.reviewStale(Set(c.map(\.step)).count)), .untouched)
                }
            } catch {
                if adopt, SaveStatus.message(error) == nil, let draft = try? await engine.draft(id),
                   draft.actor.hasPrefix(StyleCardTrial.actorPrefix), draft.baseline != (await engine.lastSeq) {
                    return (.failed(StyleCardTrial.stale), .untouched)
                }
                return Self.failed(error)
            }
            guard let round else { return (.done, .saved) }
            var write = WriteResult.saved
            for sibling in ReviewItems.siblings(round: round, except: id, in: await engine.liveDrafts()) {
                do { try await engine.discardDraft(sibling, actor: "user") } // 刚好自己丢了的会报「已经丢弃」，不算
                catch { if let message = SaveStatus.message(error) { write = .unsaved(message) } }
            }
            let left = ReviewItems.siblings(round: round, except: id, in: await engine.liveDrafts())
            return (left.isEmpty ? .done : .partly(UIText.reviewVersionsLeft(left.count)), write)
        }, finished)
    }

    func enqueueComparison(round: String, baseline: Int64, drafts: [Int64], chosen: ReviewDraftReference?,
                           basis: String?, finished: @escaping @Sendable (Outcome) -> Void) {
        append({ await $0.decideComparison(round, baseline: baseline, drafts: drafts, chosen: chosen, basis: basis) }, finished)
    }

    /// 等已经排上的都做完。
    func drain() async {
        await lock.withLock { tail }?.value
    }

    /// 关作品、退出时用：不再收新的，等排着的都做完，再关引擎。
    func closeEngine() async {
        let last = lock.withLock {
            closed = true
            return tail
        }
        await last?.value
        await engine.close()
    }

    private func append(_ step: @escaping @Sendable (Engine) async -> Step,
                        _ finished: @escaping @Sendable (Outcome) -> Void) {
        let engine = engine, saves = saves
        let refused = lock.withLock {
            guard !closed else { return true }
            let previous = tail
            saves.begin()
            tail = Task.detached {
                await previous?.value
                let (outcome, write) = await step(engine)
                saves.end(write) // 在回话之前：调用方拿到结果时顶栏已经记好
                finished(outcome)
            }
            return false
        }
        if refused { finished(.dropped(UIText.workClosed)) }
    }

    private static func run(_ intent: TimelineIntent, on engine: Engine) async -> Step {
        switch await resolve(intent, on: engine) {
        case .drop(let why):
            return (.dropped(why), .untouched)
        case .run(let command):
            do {
                _ = try await engine.perform(command, actor: "user")
                return (.done, .saved)
            } catch {
                return failed(error)
            }
        }
    }

    /// 文档副本只活在这个函数里：定位完就放。
    private static func resolve(_ intent: TimelineIntent, on engine: Engine) async -> TimelineIntent.Resolution {
        intent.resolve(in: await engine.document())
    }
}

private extension Engine {
    // 同一次 actor 调用校验基线并采用，主线命令无法插进来。
    func decideComparison(_ round: String, baseline: Int64, drafts: [Int64], chosen: ReviewDraftReference?,
                          basis: String?) -> EditQueue.Step {
        do {
            if let chosen {
                guard lastSeq == baseline, let draft = try draft(chosen.id), draft.reviewReference == chosen,
                      draft.basis == basis else { return (.failed(ThreeVersions.staleMessage), .untouched) }
                let key = "\(round)/\(chosen.id)"
                let outcome: DraftOutcome
                if try reviewRound(round) != nil {
                    outcome = try chooseReviewDraft(roundID: round, draft: chosen, actor: "user", requestKey: key)
                    if case .adopted = outcome { return (.done, .saved) }
                } else {
                    if draft.status == .open {
                        _ = try submitForReview(roundID: ComparisonReview.fallbackID(round, chosen.id), baselineSeq: baseline,
                                                candidates: [(chosen, "采用比较候选")], policy: .manualOnly)
                    }
                    outcome = try adoptDraft(chosen.id, actor: "user", requestKey: key)
                }
                if case .conflicts = outcome { return (.failed(ThreeVersions.staleMessage), .untouched) }
            }
            var left = 0, write = chosen == nil ? WriteResult.untouched : .saved
            for id in drafts where id != chosen?.id {
                do {
                    if let status = try draft(id)?.status, status == .open || status == .pending {
                        try discardDraft(id, actor: "user")
                        if write == .untouched { write = .saved }
                    }
                } catch {
                    left += 1
                    if let message = SaveStatus.message(error) { write = .unsaved(message) }
                }
            }
            if left == 0 { return (.done, write) }
            if chosen == nil, case .unsaved(let message) = write { return (.failed(message), write) }
            let why = UIText.reviewVersionsLeft(left)
            return (chosen == nil ? .failed(why) : .partly(why), write)
        } catch { return EditQueue.failed(error, error.localizedDescription) }
    }
}
