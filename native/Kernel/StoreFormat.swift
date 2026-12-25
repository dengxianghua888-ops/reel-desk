// 工程库的格式：连接设置、建表、版本号核对和逐级升级。
//
// meta 表记 schema、diff_format、time_base 三项。打开时版本号要和本版本完全一致；旧到能逐级升上来的
// 在打开时的一个事务里升级（`upgradeSteps`），升级后旧版程序会被格式检查挡住。
import Foundation

extension Store {
    static let formatVersion = ["schema": "3", "diff_format": "clip-v6", "time_base": "\(TimeBase.perSecond)"]
    /// 就地升级的步骤，按顺序逐级跑，全部在打开时的一个事务里。加一级格式：`formatVersion` 换成新值，
    /// 这里末尾加一步（把 meta 的这一项从旧值升到新值，需要时顺带改表）。
    static let upgradeSteps: [UpgradeStep] = [
        // clip-v1 的差异没有素材字段，clip-v2 照读（缺的字段按空），只改版本号；
        // 改过之后旧版程序会被格式检查挡住，不会把新差异读错。
        UpgradeStep(key: "diff_format", from: "clip-v1", to: "clip-v2") { _ in },
        // clip-v3 多了成组的差异（采用一条建议，`Diff.group`）和草稿旁表；旧差异照读。
        UpgradeStep(key: "diff_format", from: "clip-v2", to: "clip-v3") { db in try Drafts.createTables(db) },
        // clip-v4 多了给素材换文件（relink_asset，`Diff.relinked`）；旧差异照读，只改版本号。
        UpgradeStep(key: "diff_format", from: "clip-v3", to: "clip-v4") { _ in },
        // clip-v5：片段多了效果字段（画面变换、音量、关键帧、蒙版、模糊），文档多了画布（`Document.canvas`、
        // `Diff.canvas`），素材多了静态图标记；标题的位置从 title.x、y 搬进片段的 transform.x、y。老程序会把这些
        // 静默丢掉，所以要升版本挡住它。搬位置在读的时候做（Clip 和 AddText 的解码），不改写日志行：日志不可变，
        // 快照按日志行的指纹认、草稿表里也有副本。草稿表加一列 closed_by（谁采用、丢弃的；老行为空）。
        // 升级前照常留底。
        UpgradeStep(key: "diff_format", from: "clip-v4", to: "clip-v5") { db in
            // 从 clip-v2 一路升上来的，clip-v3 那一步已经按新表结构建了这一列。
            if try db.scalar("SELECT count(*) FROM pragma_table_info('draft') WHERE name = 'closed_by'") == "0" {
                try db.exec("ALTER TABLE draft ADD COLUMN closed_by TEXT")
            }
        },
        // clip-v6：片段多了调色（`grade`，套 LUT）和开头的转场（`transition`），素材多了 LUT 的格子边长
        // （`MediaInfo.lut`）。老程序会把它们静默丢掉，所以升版本挡住；旧差异照读，只改版本号，升级前照常留底。
        UpgradeStep(key: "diff_format", from: "clip-v5", to: "clip-v6") { _ in },
        UpgradeStep(key: "schema", from: "2", to: "3") { db in try Drafts.createReviewTables(db) },
    ]

    struct UpgradeStep: Sendable {
        let key: String
        let from: String
        let to: String
        let migrate: @Sendable (Connection) throws -> Void

        /// 留底目录名里的旧格式名：clip-v2 这种直接用，纯数字的带上项名（schema-2）。
        var oldFormatName: String { from.first?.isLetter == true ? from : key + "-" + from }
    }

    static func configure(_ db: Connection) throws {
        guard try db.scalar("PRAGMA journal_mode=WAL")?.lowercased() == "wal" else {
            throw KernelError.corrupt("无法切换到 WAL 模式")
        }
        try db.exec("PRAGMA synchronous=FULL")
        try db.exec("PRAGMA fullfsync=OFF")
        try db.exec("PRAGMA checkpoint_fullfsync=OFF")
        // 前台提交时不顺带做检查点；检查点在快照线程上做。
        try db.exec("PRAGMA wal_autocheckpoint=0")
    }

    /// 新库建表；旧库核对版本号，要升级的先调 `beforeUpgrade`（参数是旧格式名，比如 clip-v2；它抛错就不升级、
    /// 库不动），再逐级升级。
    static func ensureSchema(_ db: Connection, beforeUpgrade: (_ oldFormat: String) throws -> Void) throws {
        let exists = try db.scalar("SELECT count(*) FROM sqlite_master WHERE type='table' AND name='journal'")
        if exists == "0" {
            try db.exec("BEGIN IMMEDIATE")
            do {
                try db.exec("""
                    CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT NOT NULL) WITHOUT ROWID;
                    CREATE TABLE IF NOT EXISTS journal(
                      seq INTEGER PRIMARY KEY, name TEXT NOT NULL, params TEXT NOT NULL,
                      actor TEXT NOT NULL, diff TEXT NOT NULL, at INTEGER NOT NULL, link INTEGER NOT NULL);
                    """)
                try Drafts.createTables(db)
                try Drafts.createReviewTables(db)
                let s = try db.prepare("INSERT OR IGNORE INTO meta(key, value) VALUES (?, ?)")
                defer { s.finalize() }
                for (k, v) in formatVersion.sorted(by: { $0.key < $1.key }) {
                    s.reset()
                    try s.bind(1, k)
                    try s.bind(2, v)
                    _ = try s.step()
                }
                try db.exec("COMMIT")
            } catch {
                try? db.exec("ROLLBACK")
                throw error
            }
        }
        try checkFormat(db, allowUpgradable: true)
        var meta = try readMeta(db)
        if let first = pendingUpgrades(&meta).first { try beforeUpgrade(first.oldFormatName) }
        try upgradeFormat(db)
        try checkFormat(db, allowUpgradable: false)
    }

    /// 读 meta，逐项核对版本号。`allowUpgradable` 时旧到能逐级升上来的也算认识。
    static func checkFormat(_ db: Connection, allowUpgradable: Bool,
                            expected: [String: String] = formatVersion) throws {
        var meta = try readMeta(db)
        if allowUpgradable { _ = pendingUpgrades(&meta) }
        for (k, v) in expected.sorted(by: { $0.key < $1.key }) where meta[k] != v {
            let old = upgradeSteps.filter { $0.key == k }.map(\.from)
            let hint = old.isEmpty ? "" : "；能自动升级的旧格式：\(old.joined(separator: "、"))"
            throw KernelError.corrupt("工程库格式不认识：\(k) 是 \(meta[k] ?? "空")，本版本认 \(v)\(hint)。"
                                      + "可能是更新版本的程序建的或升级过的工程，请用新版本打开")
        }
    }

    /// 从 `meta` 出发，按顺序找出要跑的升级步骤（同时把 `meta` 推到升级后的样子）。
    private static func pendingUpgrades(_ meta: inout [String: String]) -> [UpgradeStep] {
        var steps: [UpgradeStep] = []
        for step in upgradeSteps where meta[step.key] == step.from {
            steps.append(step)
            meta[step.key] = step.to
        }
        return steps
    }

    /// 旧格式就地升级：逐级跑每一步并改 meta 的版本号，全在一个事务里，中途失败整个回滚。
    private static func upgradeFormat(_ db: Connection) throws {
        var meta = try readMeta(db)
        let steps = pendingUpgrades(&meta)
        guard !steps.isEmpty else { return }
        try db.exec("BEGIN IMMEDIATE")
        do {
            let s = try db.prepare("UPDATE meta SET value = ? WHERE key = ? AND value = ?")
            defer { s.finalize() }
            for step in steps {
                try step.migrate(db)
                s.reset()
                try s.bind(1, step.to)
                try s.bind(2, step.key)
                try s.bind(3, step.from)
                _ = try s.step()
                guard db.changes == 1 else { throw KernelError.corrupt("升级 \(step.key) 到 \(step.to) 时 meta 对不上") }
            }
            try db.exec("COMMIT")
        } catch {
            try? db.exec("ROLLBACK")
            throw error
        }
    }

    private static func readMeta(_ db: Connection) throws -> [String: String] {
        let s = try db.prepare("SELECT key, value FROM meta")
        defer { s.finalize() }
        var meta: [String: String] = [:]
        while try s.step() { meta[s.text(0) ?? ""] = s.text(1) ?? "" }
        return meta
    }
}
