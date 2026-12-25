import Agent
import Foundation
import Kernel

struct ComparisonFrameKey: Equatable {
    let work, round, basis: String
    let time: Ticks

    func accepts(_ result: Self) -> Bool {
        work == result.work && round == result.round && basis == result.basis && time == result.time
    }
}

enum ComparisonReview {
    private static let fallbackPrefix = "three-versions/"

    static func fallbackID(_ round: String, _ draft: Int64) -> String { "\(fallbackPrefix)\(round)/\(draft)" }

    static func isComparison(_ review: ReviewRound) -> Bool {
        review.draftIDs.count == Team.maxVersions || review.roundID.hasPrefix(fallbackPrefix)
    }

    static func fallbackRound(_ review: ReviewRound) -> String? {
        guard review.roundID.hasPrefix(fallbackPrefix) else { return nil }
        return review.roundID.dropFirst(fallbackPrefix.count).split(separator: "/").first.map(String.init)
    }
}

@MainActor
final class ThreeVersions {
    struct Column {
        var status = "进行中"
        var summary: VersionSummary?
        var reference: ReviewDraftReference?
        var key: ComparisonFrameKey?
        var image: Data?
        var frameError: String?
    }

    nonisolated static let staleMessage = "工程已改，请重新出三版"
    let engine: Engine
    let work: String
    private(set) var columns: [Column] = []
    private(set) var selected: Int?
    private(set) var message = ""
    private(set) var running = false
    private(set) var deciding = false
    private(set) var stale = false
    private var round: String?
    private var baseline: Int64?
    private var latestSeq: Int64 = 0
    private var drafts: [Int64] = []
    private var token = UUID()
    private var restoring = false
    private var frames: [Int: Task<Void, Never>] = [:]
    var changed: (() -> Void)?

    init(engine: Engine, work: String) {
        self.engine = engine
        self.work = work
    }

    func begin() -> UUID? {
        guard !running, !restoring, !deciding, drafts.isEmpty else { return nil }
        clear()
        columns = Team.intents.map { _ in Column() }
        running = true
        changed?()
        return token
    }

    func cancel() {
        guard running else { return }
        token = UUID()
        running = false
        columns = Team.intents.map { _ in Column(status: "已取消") }
        changed?()
    }

    func fail(_ id: UUID, _ reason: String) {
        guard token == id, running else { return }
        running = false
        columns = Team.intents.map { _ in Column(status: "失败") }
        message = reason
        changed?()
    }

    @discardableResult
    func restore(at time: Ticks) -> Task<Void, Never> {
        let id = token
        restoring = true
        return Task {
            defer { if token == id { restoring = false } }
            do {
                guard let restored = try await engine.restoreComparison() else { return }
                try await load(id, round: restored.round, baseline: restored.baseline, ids: restored.ids,
                               statuses: restored.statuses, at: time)
            } catch {
                guard token == id else { return }
                columns = Team.intents.map { _ in Column(status: "读取失败") }
                message = error.localizedDescription
                changed?()
            }
        }
    }

    func complete(_ id: UUID, _ result: TeamResult, at time: Ticks) async throws {
        guard id == token else { return }
        let statuses = result.versions.map { version in
            switch version.state {
            case .proposed, .previewOnly: return "完成"
            case .failed(let reason): return "失败：\(reason)"
            case .cancelled: return "已取消"
            case .stale, .conflicts: return Self.staleMessage
            default: return "失败：没有有效改动"
            }
        }
        var notice = result.versions.allSatisfy({ $0.state == .previewOnly }) ? "部分候选改动相同，仍可手动采用一版" : ""
        do { try await engine.holdFallbackCandidates(result) }
        catch { notice = "未能保存比较候选：\(error.localizedDescription)" }
        try Task.checkCancellation()
        try await load(id, round: result.round, baseline: result.baselineSeq, ids: result.versions.map(\.draft),
                       statuses: statuses, at: time)
        if token == id, !stale, !notice.isEmpty {
            message = notice
            changed?()
        }
    }

    private func load(_ id: UUID, round: String, baseline: Int64?, ids: [Int64?], statuses: [String], at time: Ticks) async throws {
        let summaries = try await Compare.summarize(ids.compactMap { $0 }, endpoint: engine)
        var next: [Column] = []
        var live: [Int64] = []
        for (draftID, status) in zip(ids, statuses) {
            var column = Column(status: status)
            if let draftID, let draft = try await engine.draft(draftID), draft.status == .open || draft.status == .pending {
                live.append(draftID)
                if status == "完成" {
                    if draft.document != nil {
                        column.summary = summaries.first { $0.draft == draftID }
                        column.reference = draft.reviewReference
                        column.key = ComparisonFrameKey(work: work, round: round, basis: draft.basis, time: time)
                    } else {
                        column.status = "无法预览：\(draft.conflicts.first?.reason ?? "草稿文档不可用")"
                    }
                }
            }
            next.append(column)
        }
        let seq = await engine.lastSeq
        guard token == id, !Task.isCancelled else { return }
        latestSeq = max(latestSeq, seq)
        self.round = round
        self.baseline = baseline
        drafts = live
        columns = next
        running = false
        if baseline == nil || baseline == latestSeq { changed?() }
        else { update(seq: latestSeq) }
    }

    func update(seq: Int64) {
        latestSeq = max(latestSeq, seq)
        guard let baseline, baseline != latestSeq, !stale, !deciding else { return }
        stale = true
        message = Self.staleMessage
        changed?()
    }

    func preview(_ index: Int) -> (Int64, Ticks)? {
        guard !deciding, columns.indices.contains(index), let reference = columns[index].reference,
              let key = columns[index].key else { return nil }
        selected = index
        changed?()
        return (reference.id, key.time)
    }

    func thumbnail(_ index: Int, grab: @escaping @Sendable (Document, Ticks) async throws -> Data) {
        guard frames[index] == nil, let key = columns[index].key, let draftID = columns[index].reference?.id else { return }
        frames[index] = Task { [weak self, engine] in
            guard let draft = try? await engine.draft(draftID), draft.basis == key.basis, let doc = draft.document else { return }
            do {
                let data = try await grab(doc, key.time)
                guard let now = try await engine.draft(draftID), now.document != nil, now.basis == key.basis,
                      !Task.isCancelled else { return }
                self?.receive(data, for: index, key: key)
            } catch {
                guard let self, !Task.isCancelled, self.columns.indices.contains(index),
                      self.columns[index].key?.accepts(key) == true else { return }
                self.columns[index].frameError = error.localizedDescription
                self.changed?()
            }
        }
    }

    func receive(_ data: Data, for index: Int, key: ComparisonFrameKey) {
        guard columns.indices.contains(index), columns[index].key?.accepts(key) == true else { return }
        columns[index].image = data
        changed?()
    }

    var canDiscard: Bool { !columns.isEmpty && !running && !deciding }
    var canAdopt: Bool { selected != nil && canDiscard && !stale }

    func decide(_ queue: EditQueue, adopt: Bool, finished: @escaping @MainActor (Bool) -> Void) {
        guard canDiscard else { return }
        if !adopt, drafts.isEmpty {
            clear()
            changed?()
            finished(true)
            return
        }
        guard let round, let baseline else { return }
        let column = selected.map { columns[$0] }
        guard !adopt || canAdopt && column?.reference != nil else { return }
        deciding = true
        changed?()
        queue.enqueueComparison(round: round, baseline: baseline, drafts: drafts,
                                chosen: adopt ? column?.reference : nil, basis: column?.key?.basis) { [weak self] outcome in
            Task { @MainActor in
                guard let self, self.round == round else { return }
                self.deciding = false
                switch outcome {
                case .done: self.clear()
                case .partly(let why):
                    self.stale = true
                    self.selected = nil
                    self.message = why
                case .failed(let why), .dropped(let why): self.message = why
                }
                self.update(seq: self.latestSeq)
                self.changed?()
                switch outcome {
                case .done, .partly: finished(true)
                default: finished(false)
                }
            }
        }
    }

    func clear() {
        token = UUID()
        frames.values.forEach { $0.cancel() }
        frames = [:]
        columns = []
        drafts = []
        round = nil
        baseline = nil
        selected = nil
        message = ""
        stale = false
        running = false
        restoring = false
    }
}

extension Engine {
    func holdFallbackCandidates(_ result: TeamResult) throws {
        guard result.reviewRound == nil, let baseline = result.baselineSeq, baseline == lastSeq else { return }
        for version in result.versions where version.state == .previewOnly {
            try Task.checkCancellation()
            guard let id = version.draft, let view = try draft(id), view.status == .open else { continue }
            _ = try submitForReview(roundID: ComparisonReview.fallbackID(result.round, id), baselineSeq: baseline,
                                    candidates: [(view.reviewReference, "第 \(version.index) 版 · \(version.intent ?? version.name)")],
                                    policy: .manualOnly)
        }
    }

    func restoreComparison() throws -> (round: String, baseline: Int64, ids: [Int64?], statuses: [String])? {
        let reviews = try pendingReviewRounds()
        if let complete = reviews.first(where: { $0.draftIDs.count == Team.maxVersions }) {
            return (complete.roundID, complete.baselineSeq, complete.draftIDs.map(Optional.some),
                    Team.intents.map { _ in "完成" })
        }
        guard let first = reviews.first(where: { ComparisonReview.fallbackRound($0) != nil }),
              let round = ComparisonReview.fallbackRound(first) else { return nil }
        var ids: [Int64?] = Team.intents.map { _ in nil }
        for review in reviews where ComparisonReview.fallbackRound(review) == round {
            guard let id = review.draftIDs.first, let view = try draft(id),
                  let member = TeamActor.parse(view.actor), member.round == round,
                  ids.indices.contains(member.index - 1) else { continue }
            ids[member.index - 1] = id
        }
        return (round, first.baselineSeq, ids, ids.map { $0 == nil ? "失败：上一轮未生成可用草稿" : "完成" })
    }

    func discardCancelledComparison(_ result: TeamResult) {
        for id in result.versions.compactMap(\.draft) {
            if let status = (try? draft(id))?.status, status == .pending || status == .open {
                _ = try? discardDraft(id, actor: "user")
            }
        }
    }
}
