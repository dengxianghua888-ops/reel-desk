// 导入旧作品的入口要算的东西：旧版在不在跑、跑着时给什么提示、旧版的数据在哪、导完每个作品怎么写。
//
// - 旧版是 12-09 的开发包，CFBundleIdentifier 是 local.editing-agent.v1；新版是 com.editing-agent.native.dev
//   （package.sh），两个不一样，查进程表不会把自己认成旧版。
// - 旧版开着时导入会撞上它正在写的库。入口先查（真的进程表在 UI 层用 NSRunningApplication 取，这里只认表），
//   开着就提示先退出；内核复制前后比对库文件（LegacyCopy）只是兜底。查是点入口时查一次，不轮询。
// - 旧版的数据目录是作品库目录下的 data（旧版默认的「~/Library/Application Support/剪辑Agent/data」就在新版
//   默认作品库「剪辑Agent/」里）。从作品库目录推，不从用户目录推：测试和冒烟的作品库在外盘临时目录里，
//   碰不到真的应用支持目录。有没有旧库（入口出不出现）由内核判断（`LegacyCopy.isLegacyDirectory`）。
// - 结果按作品一行：哪个旧作品、导成了哪个新作品（或以前导过、没导、没导成）、损失清单和补充说明。导一个出
//   一行（内核的进度：复制、开始导第几个、导完一个），跑完最上面一句总数。
import Foundation
import Kernel

/// 导入结果里的一个旧作品。
struct LegacyRow: Equatable, Sendable {
    /// 旧作品：所在工程 · 作品名。
    let title: String
    /// 导得怎么样。
    let result: String
    let failed: Bool
    /// 损失清单，再加补充说明。
    let details: [String]
}

/// 导入进度在表单上的一步：状态那一行换字，或者一个作品导完了、多一段结果。
enum LegacyStep: Equatable, Sendable {
    case status(String)
    case finished(LegacyRow)
}

/// 一次导入的结果：最上面一句总数，下面按作品一行。
struct LegacyReport: Equatable, Sendable {
    let summary: String
    let rows: [LegacyRow]
}

enum LegacyApp {
    static let bundleID = "local.editing-agent.v1"

    /// 作品库目录 `library` 对应的旧版数据目录。
    static func dataDirectory(library: String) -> String {
        (library as NSString).appendingPathComponent("data")
    }

    /// 进程表（各进程的 bundle id，没有的为 nil）里有没有旧版。
    static func running(_ table: [String?]) -> Bool {
        table.contains(bundleID)
    }

    /// 入口上该写的提示：旧版开着时叫人先退出，没开为 nil。
    static func hint(_ table: [String?]) -> String? {
        running(table) ? UIText.legacyRunning : nil
    }

    /// 一个旧作品的结果怎么写。`names` 是作品库里作品 id 到名字（导完重读的）。
    static func row(_ work: LegacyWork, _ result: LegacyImportOutcome.Result, losses: [String], note: String?,
                    names: [String: String]) -> LegacyRow {
        let text: String
        switch result {
        case .imported(let id): text = UIText.legacyImported(names[id])
        case .alreadyImported(let id): text = UIText.legacyAlready(names[id])
        case .skipped: text = UIText.legacySkipped
        case .failed(let why): text = UIText.legacyWorkFailed(why)
        }
        let failed: Bool = { if case .failed = result { return true }; return false }()
        return LegacyRow(title: title(work), result: text, failed: failed, details: losses + (note.map { [$0] } ?? []))
    }

    /// 旧作品怎么称呼：所在工程 · 作品名。
    static func title(_ work: LegacyWork) -> String {
        work.project.isEmpty ? work.name : "\(work.project) · \(work.name)"
    }

    /// 内核报的一次进度在表单上怎么写。`names` 只在导完一个时才调（作品库里作品 id 到名字）。
    static func step(_ p: LegacyImportProgress, names: () -> [String: String]) -> LegacyStep {
        switch p.stage {
        case .copying: return .status(UIText.legacyCopying)
        case .importing: return .status(UIText.legacyProgress(p.index, of: p.total, p.work.map(title) ?? ""))
        case .finished(let o): return .finished(row(o.work, o.result, losses: o.losses, note: o.note, names: names()))
        }
    }

    /// 一次导入的结果。`names` 是作品库里作品 id 到名字（导完重读的）。
    static func report(_ outcomes: [LegacyImportOutcome], names: [String: String]) -> LegacyReport {
        LegacyReport(summary: summary(outcomes.map(\.result)),
                     rows: outcomes.map { row($0.work, $0.result, losses: $0.losses, note: $0.note, names: names) })
    }

    /// 结果最上面的一句：导成几个、以前导过几个、没导几个、没导成几个，是 0 的不写。
    static func summary(_ results: [LegacyImportOutcome.Result]) -> String {
        var counts = [0, 0, 0, 0]
        for r in results {
            switch r {
            case .imported: counts[0] += 1
            case .alreadyImported: counts[1] += 1
            case .skipped: counts[2] += 1
            case .failed: counts[3] += 1
            }
        }
        let parts = zip(counts, UIText.legacyCounts).filter { $0.0 > 0 }.map { "\($0.1) \($0.0) 个" }
        return parts.isEmpty ? UIText.legacyNothing : parts.joined(separator: "，")
    }
}
