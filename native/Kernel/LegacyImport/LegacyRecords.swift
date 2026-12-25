// 旧作品导到了哪：作品库 library.sqlite 里的 legacy_imports 表，一个旧作品一行（K-14b）。表和作品表在
// `Library.open` 里一起建（CREATE TABLE IF NOT EXISTS）；没有这张表的老作品库打开时补上，作品表不动。
//
//   work 旧作品 id · revision 导的是哪个版本 · project 导成的新作品 id · done 导完了没有
//   last_seq 新作品里导入最后一步的日志序号（每执行一步更新一次）· losses 损失清单（给人看的行，JSON 数组；
//   命令全执行完、设撤销底线之前记下）
//
// 续跑时靠 last_seq 判断没导完的那个新作品有没有人动过（`LegacyImporter`）：日志头等于它，就是没人动过。新作品
// 设了撤销底线就是导完了，只差标记，照这里记下的损失清单标上。
import Foundation

/// legacy_imports 表的一行。
public struct LegacyImportRecord: Equatable, Sendable {
    /// 旧作品 id。
    public let work: String
    public let revision: String
    /// 导成的新作品 id。
    public let project: String
    public let done: Bool
    /// 新作品里导入最后一步的日志序号。
    public let lastSeq: Int64
    /// 损失清单，一行一条（`LegacyPlan.lossLines` 的写法）。命令还没全执行完时是空的。
    public let losses: [String]
}

extension Library {
    /// 全部导入记录，按开始时间排。界面列「从旧版导进来的作品」和它们的损失清单用。
    public func legacyImports() throws -> [LegacyImportRecord] {
        try records("ORDER BY started_at, work", nil)
    }

    /// 一个旧作品的导入记录；没导过是 nil。
    public func legacyImport(_ work: String) throws -> LegacyImportRecord? {
        try records("WHERE work = ?1", work).first
    }

    /// 开始导一个旧作品：记下导成哪个新作品，日志序号从 0 起。原来有这一行（上次没导完）就换掉。
    func beginLegacyImport(_ work: LegacyWork, project: String) throws {
        try write("INSERT OR REPLACE INTO legacy_imports(work, revision, project, done, last_seq, losses, started_at) "
                  + "VALUES (?1, ?2, ?3, 0, 0, '[]', ?4)") { s in
            try s.bind(1, work.id)
            try s.bind(2, work.revision)
            try s.bind(3, project)
            try s.bind(4, Store.nowMillis())
        }
    }

    /// 导入又执行了一步。`losses` 给了就一并记下（命令全执行完、设底线之前）。
    func noteLegacyImport(_ work: String, lastSeq: Int64, losses: [String]? = nil) throws {
        let json = try losses.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
        try write("UPDATE legacy_imports SET last_seq = ?2, losses = IFNULL(?3, losses) WHERE work = ?1") { s in
            try s.bind(1, work)
            try s.bind(2, lastSeq)
            if let json { try s.bind(3, json) } else { try s.bindNull(3) }
        }
    }

    /// 导完了：记下最后一步的序号和损失清单。
    func finishLegacyImport(_ work: String, lastSeq: Int64, losses: [String]) throws {
        let json = String(decoding: try JSONSerialization.data(withJSONObject: losses), as: UTF8.self)
        try write("UPDATE legacy_imports SET done = 1, last_seq = ?2, losses = ?3, finished_at = ?4 WHERE work = ?1") { s in
            try s.bind(1, work)
            try s.bind(2, lastSeq)
            try s.bind(3, json)
            try s.bind(4, Store.nowMillis())
        }
    }

    private func write(_ sql: String, _ bind: (Statement) throws -> Void) throws {
        try locked {
            let s = try db.prepare(sql)
            defer { s.finalize() }
            try bind(s)
            _ = try s.step()
        }
    }

    private func records(_ tail: String, _ work: String?) throws -> [LegacyImportRecord] {
        try locked {
            let s = try db.prepare("SELECT work, revision, project, done, last_seq, losses FROM legacy_imports " + tail)
            defer { s.finalize() }
            if let work { try s.bind(1, work) }
            var out: [LegacyImportRecord] = []
            while try s.step() {
                let losses = (try? JSONSerialization.jsonObject(with: Data((s.text(5) ?? "[]").utf8))) as? [String]
                out.append(LegacyImportRecord(work: s.text(0) ?? "", revision: s.text(1) ?? "", project: s.text(2) ?? "",
                                              done: s.int64(3) != 0, lastSeq: s.int64(4), losses: losses ?? []))
            }
            return out
        }
    }
}
