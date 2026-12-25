// 旧作品导入（K-14a）：把旧版一个作品的当前版本换成导入计划，包括要执行的命令和损失清单。
//
// 计划只是数据，不写库。K-14b 照它做：
// 1. 每个素材按 `sources` 找文件、登记（import_asset），找不到的用 `LegacySource.placeholder` 登记。
// 2. 依次执行 `commands`，执行者记 import。
// 3. 把 `losses` 给界面看，同时存一份。
// 写工程只走命令（不变量第 4 条）：画布用 set_canvas，每个旧元素一条 insert_clip，
// 位置、缩放、音量、关键帧、蒙版、模糊都放在片段里一次放上，一个元素一步。
//
// 出计划前先在内存里按占位素材整份试跑一遍。放不上的（重叠、出点超出素材这些）拿掉，记进损失清单，
// 所以计划里的命令都能执行。
import Foundation

/// 损失清单的一条：什么没导或只能近似，为什么。
public struct LegacyLoss: Codable, Equatable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable {
        /// 没导。
        case dropped
        /// 导了，但和原来不完全一样。
        case approximated
        /// 原片找不到：片段保留，待重新关联（K-14b 登记素材时填）。
        case sourceMissing
        /// 整个作品没导。
        case skipped

        /// 给人看的叫法。
        public var label: String {
            switch self {
            case .dropped: return "没导"
            case .approximated: return "近似"
            case .sourceMissing: return "原片找不到，片段保留，待重新关联"
            case .skipped: return "整个作品没导"
            }
        }
    }

    public var kind: Kind
    /// 旧元素的 id（新工程里片段的 id 和它一样）；整个作品的事是 nil。
    public var element: String?
    public var what: String
    public var why: String

    public init(kind: Kind, element: String?, what: String, why: String) {
        self.kind = kind
        self.element = element
        self.what = what
        self.why = why
    }
}

/// 一个旧作品的导入计划。
public struct LegacyPlan: Sendable {
    public var work: LegacyWork
    /// 我们的素材 id → 旧素材版本。素材 id 就是旧的 assetVersion id。
    public var sources: [String: LegacySource]
    /// 依次执行的命令。不含 import_asset，那由 K-14b 按找到的文件登记，排在最前面。
    public var commands: [any EditCommand]
    public var losses: [LegacyLoss]

    /// 新工程上记的来处，续跑时据此跳过已经导过的作品。
    public var importedFrom: String { "\(work.id)@\(work.revision)" }

    /// 损失清单按「种类、什么、为什么」合并计数，给人看（逐个元素的在 `losses` 里）。
    public var lossSummary: [(loss: LegacyLoss, count: Int)] {
        var counts: [LegacyLoss: Int] = [:]
        var order: [LegacyLoss] = []
        for l in losses {
            let key = LegacyLoss(kind: l.kind, element: nil, what: l.what, why: l.why)
            if counts[key] == nil { order.append(key) }
            counts[key, default: 0] += 1
        }
        return order.map { ($0, counts[$0]!) }
    }

    /// 给人看的损失清单，一类一行，比如「[没导] 转场（交叉淡化）：新版还没有这个效果（2 处）」。
    public var lossLines: [String] {
        lossSummary.map { "[\($0.loss.kind.label)] \($0.loss.what)：\($0.loss.why)" + ($0.count > 1 ? "（\($0.count) 处）" : "") }
    }
}

public enum LegacyImport {
    /// 引擎认得的旧文档：opencut。legacy-v05 的读法冻结树里没有（compat/v05 是空的），整个作品记一笔跳过。
    static let engine = "opencut"

    /// 读一个作品的当前版本，出导入计划。读不到文档时抛错；文档读得到但不认识的，计划里没有命令，只有一条跳过。
    /// `media` 按素材版本 id 换掉旧的 mediaFacts（导入时用重新探测出来的属性：旋转、HDR 这些旧版没记）。
    public static func plan(_ work: LegacyWork, in store: LegacyStore,
                            media: [String: MediaInfo] = [:]) throws -> LegacyPlan {
        let document = try store.document(of: work)
        var plan = LegacyPlan(work: work, sources: [:], commands: [], losses: [])
        guard document["engineId"] as? String == engine, let payload = document["nativePayload"] as? [String: Any] else {
            let engine = document["engineId"] as? String ?? "未知"
            plan.losses.append(LegacyLoss(kind: .skipped, element: nil, what: "整个作品（\(engine) 格式）",
                                          why: "旧版这种格式的读法没有留下来"))
            return plan
        }
        var bindings: [String: String] = [:]
        for (media, binding) in document["assetBindings"] as? [String: Any] ?? [:] {
            if let version = (binding as? [String: Any])?["assetVersionId"] as? String { bindings[media] = version }
        }
        var mapper = LegacyMapper(settings: payload["settings"] as? [String: Any] ?? [:], bindings: bindings) {
            guard var source = try store.source($0) else { return nil }
            source.media = media[$0] ?? source.media
            return source
        }
        try mapper.map(payload)
        for effect in try store.effects(of: work.id) {
            mapper.lose(.dropped, effect.target, effect.what, "新版还没有这个效果")
        }
        plan.sources = mapper.sources
        plan.losses = mapper.losses
        plan.commands = rehearse(mapper.commands, sources: mapper.sources, losses: &plan.losses)
        return plan
    }

    /// 在内存里按占位素材试跑：放不上的命令拿掉，记一笔。
    static func rehearse(_ commands: [any EditCommand], sources: [String: LegacySource],
                         losses: inout [LegacyLoss]) -> [any EditCommand] {
        var doc = Document()
        for (id, source) in sources.sorted(by: { $0.key < $1.key }) {
            _ = try? ImportAsset(asset: source.placeholder(id: id)).apply(to: &doc)
        }
        var kept: [any EditCommand] = []
        for command in commands {
            do {
                _ = try command.apply(to: &doc)
                kept.append(command)
            } catch {
                let clip = (command as? InsertClip)?.clip
                let reason = if case KernelError.invalid(let message) = error { message } else { "\(error)" }
                losses.append(LegacyLoss(kind: .dropped, element: clip?.id,
                                         what: clip.map { "从 \(LegacyMapper.clock($0.start)) 开始的片段" } ?? type(of: command).action,
                                         why: "新版放不上（\(reason)）"))
            }
        }
        return kept
    }
}
