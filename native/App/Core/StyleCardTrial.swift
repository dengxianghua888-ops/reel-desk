import Agent
import Foundation
import Kernel

struct StyleCardTrial: Encodable, Sendable {
    let card: StyleCardV1
    let clipID, title, basis: String
    let key: UUID
    // 请求键由内核单独保存，规范参数只编码试做输入。
    private enum CodingKeys: String, CodingKey { case card, clipID, title, basis }

    static let actorPrefix = "user:style-trial:"
    struct Stale: LocalizedError { var errorDescription: String? { StyleCardTrial.stale } }
    static let stale = "工程已修改，请重新试做"

    static func check(_ card: StyleCardV1, clipID: String, document: Document) throws {
        _ = try StyleCardPlan.make(card: card, clipID: clipID, title: "标题", document: document, trialID: UUID())
    }
}

extension Engine {
    /// 在同一个引擎调用内完成计划、草稿落盘和提交审阅，避免主线编辑插到两次写入之间。
    func submitStyleTrial(_ trial: StyleCardTrial) throws -> Int64 {
        let key = trial.key.uuidString
        let actor = StyleCardTrial.actorPrefix + key
        let arguments = String(decoding: try CanonicalJSON.encode(trial), as: UTF8.self)
        var request = ToolRequest(key: key, tool: "style_card_trial", arguments: arguments)
        let receipt: DraftReceipt
        if let previous = try toolReplay(actor: actor, key: key, tool: request.tool, arguments: arguments) {
            if try reviewRound(key) != nil { return previous.draft }
            guard previous.baseline == lastSeq, trial.basis == projectBasis else {
                if previous.draftStatus == .open { try discardDraft(previous.draft, actor: actor) }
                throw StyleCardTrial.Stale()
            }
            receipt = previous
        } else {
            let basis = projectBasis
            guard trial.basis == basis else { throw StyleCardTrial.Stale() }
            let plan = try StyleCardPlan.make(card: trial.card, clipID: trial.clipID, title: trial.title,
                                              document: document(), trialID: trial.key)
            let canvas = plan.canvasChange.flatMap(\.new).map { "全作品画布改为 \($0.width)×\($0.height)" }
            // 审阅标题和说明随批量写入回执落盘，重复提交沿用同一份。
            request.extra = [plan.reviewTitle, canvas, plan.volumePreservedReason].compactMap { $0 }.joined(separator: "\n")
            guard let written = try performInDraft(plan.commands, actor: actor, basis: basis, request: request) else {
                throw StyleCardTrial.Stale()
            }
            receipt = written
        }
        guard let draft = try draft(receipt.draft), let title = receipt.extra else {
            throw KernelError.invalid("试做草稿已不可用，请重新试做")
        }
        _ = try submitForReview(roundID: key, baselineSeq: receipt.baseline,
                                candidates: [(draft.reviewReference, title)], policy: .manualOnly)
        return draft.id
    }
}
