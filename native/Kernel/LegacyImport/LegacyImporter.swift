// 旧作品导入（K-14b）：把旧版数据目录里的作品一个一个导成作品库里的新作品。只往新作品库写，旧目录只读。
//
// 1. 复制旧库（`LegacyCopy`），只读副本；跑完删副本，成功失败都删。
// 2. 每个作品：先出一遍计划，知道用到哪些素材；给素材找文件、探测（探测由调用方注入，内核不碰媒体框架）：
//    - 拷进旧版的那份（blobs）在：克隆到新作品目录的「导入的素材/」，用原来的文件名，撞名加 -2、-3。只克隆，
//      不整份复制：克隆不了（不在同一个盘）就原地登记旧目录里那份，只读不动，损失清单每个素材记一行，带名字和
//      它在旧目录里的路径（删旧版数据前要另存哪几个）。
//    - 不在就找原处引用的路径。
//    - 都没有：登记占位素材（`LegacySource.placeholder`），片段照样导，损失清单记一行；以后找到文件用
//      relink_asset 带 force、原因写 `LegacyImport.missingReason` 换上。
//    再按探测出来的真实属性重新出计划（旋转、HDR 在这一步更正），建新作品，一条条执行（actor 是 import），
//    每执行一步在 legacy_imports 里记下日志序号；全部执行完记下损失清单，设撤销底线（UndoFloor.swift，用户撤不回
//    导入以前），再标成导完。新作品和作品库是两个库，底线和导完不在一个事务里，所以续跑认底线。
// 3. 续跑：导完的跳过。上次没导完的，新作品设了底线，就是导完了只差标记：照记下的损失清单标上，不删、不重导，
//    之后有人改过也一样。没设底线的，新作品的日志头等于记下的序号（或者只多一条、也是导入写的：上次正好
//    停在执行完、还没记下的那一刻），说明没人动过，标记删除后重导；比它新，说明有人打开改过，不删，另导一份
//    放在旁边。用户删掉了的，直接重导。都是 O(1) 的判断。
// 4. 一个作品失败不挡别的作品，记在结果里；它那一行留着没导完，下次续跑。
// 5. 进度：先报在复制，之后每个作品报两次（开始、导完带结果），在 run 自己的执行上下文里同步调。两个作品之间
//    查取消，取消了抛 CancellationError：导完的照常算导完，没开始的下次续跑。正在导的那个照常收尾；它的探测
//    因为取消报错时，它停下、留着没导完（下次续跑删掉重导），不当成属性近似记进清单。
import Foundation

/// 导入进行到哪了（`LegacyImport.run` 的 progress）。
public struct LegacyImportProgress: Equatable, Sendable {
    public enum Stage: Equatable, Sendable {
        /// 复制旧库、核对。还不知道有几个作品。
        case copying
        /// 开始导第 `index` 个。
        case importing
        /// 第 `index` 个导完了：导成、以前导过、跳过、失败都发，带结果。
        case finished(LegacyImportOutcome)
    }

    public let stage: Stage
    /// 第几个，从 1 起；复制时为 0。
    public let index: Int
    /// 一共几个；复制时为 0。
    public let total: Int
    /// 复制时为 nil。
    public let work: LegacyWork?

    public init(stage: Stage, index: Int, total: Int, work: LegacyWork?) {
        self.stage = stage
        self.index = index
        self.total = total
        self.work = work
    }
}

/// 一个旧作品导得怎么样。
public struct LegacyImportOutcome: Equatable, Sendable {
    public enum Result: Equatable, Sendable {
        /// 导成了这个新作品。
        case imported(project: String)
        /// 以前导完过，这次跳过。
        case alreadyImported(project: String)
        /// 格式认不得，整个没导（原因在损失清单里）。
        case skipped
        /// 出错了，下次续跑。
        case failed(String)
    }

    public let work: LegacyWork
    public let result: Result
    /// 损失清单，一行一条。
    public let losses: [String]
    /// 给用户的补充说明，比如上次没导完的那份有人改过、留着没动。
    public let note: String?
}

extension LegacyImport {
    /// 导入写进日志的 actor。
    public static let actor = "import"
    /// 原片找不到、登记了占位的素材，以后换上文件时 relink_asset 的 reason，也是素材检查给它的说明。
    public static let missingReason = "旧作品导入时原片不在"
    /// 占位素材的指纹开头。
    public static let placeholderPrefix = "legacy:"

    /// 探测一个文件的媒体属性（媒体线的探测）。
    public typealias Probe = @Sendable (String) async throws -> MediaInfo
    /// 进度回调，在 run 的执行上下文里同步调。
    public typealias Progress = @Sendable (LegacyImportProgress) -> Void

    /// 把旧版数据目录 `old` 里的作品导进作品库 `library`。旧版在不在跑由界面先查；复制时库在变、库坏了、两个
    /// 目录没分开时抛错，什么都不导。任务取消了，在两个作品之间抛 CancellationError。
    public static func run(from old: String, into library: Library, probe: Probe,
                           progress: Progress = { _ in }) async throws -> [LegacyImportOutcome] {
        try await run(from: old, into: library, probe: probe, progress: progress, clone: FormatBackup.standard.clone)
    }

    /// 克隆一步可以给测试换掉。
    static func run(from old: String, into library: Library, probe: Probe, progress: Progress = { _ in },
                    clone: (String, String) throws -> Void) async throws -> [LegacyImportOutcome] {
        progress(LegacyImportProgress(stage: .copying, index: 0, total: 0, work: nil))
        let copy = try LegacyCopy.make(from: old, library: library.directory)
        defer { copy.remove() }
        let store = try copy.open()
        let works = try store.works()
        var out: [LegacyImportOutcome] = []
        for (n, work) in works.enumerated() {
            try Task.checkCancellation()
            progress(LegacyImportProgress(stage: .importing, index: n + 1, total: works.count, work: work))
            let outcome: LegacyImportOutcome
            do {
                outcome = try await importWork(work, store: store, library: library, probe: probe, clone: clone)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                outcome = LegacyImportOutcome(work: work, result: .failed("\(error)"), losses: [], note: nil)
            }
            out.append(outcome)
            progress(LegacyImportProgress(stage: .finished(outcome), index: n + 1, total: works.count, work: work))
        }
        return out
    }

    private static func importWork(_ work: LegacyWork, store: LegacyStore, library: Library, probe: Probe,
                                   clone: (String, String) throws -> Void) async throws -> LegacyImportOutcome {
        var note: String?
        if let record = try library.legacyImport(work.id) {
            if record.done {
                return LegacyImportOutcome(work: work, result: .alreadyImported(project: record.project),
                                           losses: record.losses, note: nil)
            }
            if let floor = try await undoFloor(record, library) {
                try library.finishLegacyImport(work.id, lastSeq: floor, losses: record.losses)
                return LegacyImportOutcome(work: work, result: .alreadyImported(project: record.project),
                                           losses: record.losses, note: nil)
            }
            if try await untouched(record, library) {
                try? library.delete(record.project)
            } else {
                note = "上次没导完的那一份已经有人改过，留着没动；这次另导了一份"
            }
        }
        let first = try plan(work, in: store)
        guard !first.commands.isEmpty else {
            return LegacyImportOutcome(work: work, result: .skipped, losses: first.lossLines, note: note)
        }
        let item = try library.create(name: work.project.isEmpty ? work.name : "\(work.project) · \(work.name)")
        try library.beginLegacyImport(work, project: item.id)
        var assets: [ImportAsset] = []
        var probed: [String: MediaInfo] = [:]
        var losses: [LegacyLoss] = []
        let folder = library.projectDirectory(item.id) + "/导入的素材"
        for (id, source) in first.sources.sorted(by: { $0.key < $1.key }) {
            guard let path = try locate(source, folder: folder, clone: clone, losses: &losses) else {
                losses.append(LegacyLoss(kind: .sourceMissing, element: nil, what: "素材「\(source.name)」",
                                         why: "旧版记的位置上都没有这个文件；找到以后重新关联"))
                assets.append(ImportAsset(asset: source.placeholder(id: id)))
                continue
            }
            let identity = try FileIdentity.read(path)
            var media = source.media
            do {
                media = try await probe(path)
            } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                losses.append(LegacyLoss(kind: .approximated, element: nil, what: "素材「\(source.name)」的属性",
                                         why: "读不出来，按旧版记的时长、宽高登记"))
            }
            probed[id] = media
            assets.append(ImportAsset(id: id, identity: identity, media: media))
        }
        var final = try plan(work, in: store, media: probed)
        final.losses = losses + final.losses
        let engine = try library.open(item.id)
        do {
            var seq: Int64 = 0
            for command in assets as [any EditCommand] + final.commands {
                seq = try await engine.perform(command, actor: actor).seq
                try library.noteLegacyImport(work.id, lastSeq: seq)
            }
            try library.noteLegacyImport(work.id, lastSeq: seq, losses: final.lossLines)
            seq = try await engine.setUndoFloor(reason: "导入旧作品「\(item.name)」", actor: actor).seq
            try library.finishLegacyImport(work.id, lastSeq: seq, losses: final.lossLines)
            await engine.close()
        } catch {
            await engine.close()
            throw error
        }
        return LegacyImportOutcome(work: work, result: .imported(project: item.id), losses: final.lossLines, note: note)
    }

    /// 素材文件在哪：拷进旧版的那份克隆过来（克隆不了就用旧目录里那份），没有再找原处引用的；都没有是 nil。
    private static func locate(_ source: LegacySource, folder: String, clone: (String, String) throws -> Void,
                               losses: inout [LegacyLoss]) throws -> String? {
        let fm = FileManager.default
        if let blob = source.blob, fm.fileExists(atPath: blob) {
            try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
            let target = unused(folder, source.name)
            do {
                try clone(blob, target)
                return target
            } catch {
                try? fm.removeItem(atPath: target)  // 克隆留下的残片，在新作品自己的目录里
                losses.append(LegacyLoss(kind: .approximated, element: nil,
                                         what: "素材「\(source.name)」（还放在旧版数据目录里：\(blob)）",
                                         why: "没法克隆进新作品（不在同一个盘），先按原位置用着；删旧版数据之前，"
                                            + "先把它另存出来，再重新关联"))
                return blob
            }
        }
        return source.candidates.first { $0 != source.blob && fm.fileExists(atPath: $0) }
    }

    /// `folder` 下还没用过的文件名：原名，撞了在扩展名前加 -2、-3。
    static func unused(_ folder: String, _ name: String) -> String {
        let base = (name as NSString).lastPathComponent.isEmpty ? "素材" : (name as NSString).lastPathComponent
        let stem = (base as NSString).deletingPathExtension, ext = (base as NSString).pathExtension
        var k = 1
        while true {
            let file = k == 1 ? base : "\(stem)-\(k)" + (ext.isEmpty ? "" : ".\(ext)")
            let path = folder + "/" + file
            if !FileManager.default.fileExists(atPath: path) { return path }
            k += 1
        }
    }

    /// 上次没导完的新作品设了撤销底线没有：设了就是命令都执行完了，返回底线的序号；没设、用户删掉了是 nil。
    static func undoFloor(_ record: LegacyImportRecord, _ library: Library) async throws -> Int64? {
        let engine: Engine
        do {
            engine = try library.open(record.project)
        } catch KernelError.invalid {
            return nil  // 用户删掉了
        }
        let floor = await engine.undoFloor
        await engine.close()
        return floor > 0 ? floor : nil
    }

    /// 上次没导完的新作品有没有人动过：日志头等于记下的序号，或者只多一条、也是导入写的。用户删掉了的也算没动。
    static func untouched(_ record: LegacyImportRecord, _ library: Library) async throws -> Bool {
        let engine: Engine
        do {
            engine = try library.open(record.project)
        } catch KernelError.invalid {
            return true  // 用户删掉了
        }
        let head = await engine.lastSeq
        var clean = head == record.lastSeq
        if head == record.lastSeq + 1 {
            clean = try await engine.entries(after: record.lastSeq, limit: 1).first?.actor == actor
        }
        await engine.close()
        return clean
    }
}
