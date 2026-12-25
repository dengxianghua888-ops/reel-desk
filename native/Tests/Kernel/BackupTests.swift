// 格式升级前的留底（FormatBackup）：升级前留一份和升级前字节一致的库和快照；克隆失败退回复制；
// 留到一半失败时不升级、库不动、同名的旧留底原样在、这次的半份清掉；当前格式打开不留底。工程库以外的
// 普通文件走公开入口，只留它本身。
import Foundation
@testable import Kernel
import Testing

@Suite struct BackupTests {
    /// 留底（克隆成功，或克隆失败退回复制）和升级前的库、快照字节一致；升级后再打开、新建的工程打开都不留底。
    @Test(arguments: [false, true])
    func upgradeKeepsACopyOfTheOldFormat(cloneFails: Bool) async throws {
        let path = try await oldProject("backup")
        let before = try files(in: (path as NSString).deletingLastPathComponent)
        #expect(before.keys.contains("p.sqlite") && before.keys.contains { $0.hasSuffix(".snap") })
        var options = StoreOptions()
        if cloneFails { options.backup.clone = { _, _ in throw KernelError.io("模拟：盘不是 APFS") } }
        await (try Engine.open(path, options: options)).close()
        #expect(try rawInt(path, "SELECT count(*) FROM meta WHERE value = 'clip-v6'") == 1)

        let made = try backups(path)
        #expect(made.count == 1 && made.first?.hasPrefix("clip-v2-") == true, "\(made)")
        let kept = try files(in: FormatBackup.directory(for: path) + "/" + made[0])
        for (name, data) in before { #expect(kept[name] == data, "留底里的 \(name) 和升级前不一样") }
        #expect(kept.keys.allSatisfy { before[$0] != nil || $0.hasSuffix("-wal") }, "\(kept.keys.sorted())")

        for _ in 0..<2 { await (try Engine.open(path)).close() }
        #expect(try backups(path) == made, "当前格式打开不该再留底")
        guard !cloneFails else { return }
        let fresh = try scratchDirectory("backup-fresh") + "/p.sqlite"
        await (try Engine.open(fresh)).close()
        #expect(!FileManager.default.fileExists(atPath: FormatBackup.directory(for: fresh)), "新建的工程不该留底")
    }

    /// 同一秒已有同名的旧留底，这次留到一半（库复制好了、下一个文件复制失败）失败：打开报错，不升级，库文件的字节
    /// 和修改时间不变；这次用的是加了 -2 的新目录，半份已清掉；旧留底原样在。
    @Test func failedBackupLeavesProjectAndOldBackupsAlone() async throws {
        let path = try await oldProject("backup-fail")
        let at = Date(timeIntervalSince1970: 1_797_000_000)
        let old = FormatBackup.directory(for: path) + "/clip-v2-" + FormatBackup.stamp(at)
        try FileManager.default.createDirectory(atPath: old, withIntermediateDirectories: true)
        try Data("旧留底".utf8).write(to: URL(fileURLWithPath: old + "/p.sqlite"))
        let (bytes, modified) = try fileState(path)

        let targets = Targets()
        var options = StoreOptions()
        options.backup = FormatBackup(
            clone: { _, _ in throw KernelError.io("模拟：克隆失败") },
            copy: { from, to in
                guard targets.add(to) == 1 else { throw KernelError.io("模拟：复制失败") }
                try FileManager.default.copyItem(atPath: from, toPath: to)
            },
            now: { at })
        do {
            _ = try Engine.open(path, options: options)
            Issue.record("留底没成应当不升级、报错")
        } catch let KernelError.io(message) {
            #expect(message.contains("留底没成"), "\(message)")
        }

        let after = try fileState(path)
        #expect(after.0 == bytes && after.1 == modified, "库文件被改了")
        #expect(try rawInt(path, "SELECT count(*) FROM meta WHERE value = 'clip-v2'") == 1)
        #expect(targets.all.count == 2 && targets.all.allSatisfy { $0.hasPrefix(old + "-2/") }, "\(targets.all)")
        #expect(!FileManager.default.fileExists(atPath: old + "-2"), "半份留底没清掉")
        #expect(try backups(path) == [(old as NSString).lastPathComponent])
        #expect(try Data(contentsOf: URL(fileURLWithPath: old + "/p.sqlite")) == Data("旧留底".utf8))
    }

    /// 公开入口：只有一个普通文件（没有 -wal、快照目录）时，留底里只有它，字节相同；文件不在就报错、不留底。
    @Test func plainFileBackupHoldsJustThatFile() throws {
        let dir = try scratchDirectory("backup-plain")
        let path = dir + "/assistants.json"
        let bytes = Data(#"{"version":1,"assistants":[{"name":"小剪"}]}"#.utf8)
        try bytes.write(to: URL(fileURLWithPath: path))
        let made = try FormatBackup.saveBeforeUpgrade(path, oldFormat: "assistants-v1")
        #expect((made as NSString).deletingLastPathComponent == dir + "/backups")
        #expect((made as NSString).lastPathComponent.hasPrefix("assistants-v1-"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: made) == ["assistants.json"])
        #expect(try Data(contentsOf: URL(fileURLWithPath: made + "/assistants.json")) == bytes)
        #expect(throws: KernelError.self) { try FormatBackup.saveBeforeUpgrade(dir + "/nope.json", oldFormat: "v1") }
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir + "/backups").count == 1)
    }
}

/// 一个旧格式（clip-v2）的工程：登记素材、放一个片段，每 2 条存一份快照（留下一份）。
private func oldProject(_ name: String) async throws -> String {
    let path = try scratchDirectory(name) + "/p.sqlite"
    let engine = try Engine.open(path, options: StoreOptions(snapshotEvery: 2))
    _ = try await engine.perform(importAsset("x"), actor: "user")
    _ = try await engine.perform(InsertClip(track: "v1", clip: clip("c", start: 0, length: second, asset: "x")),
                                 actor: "user")
    await engine.close()
    try rawExec(path, "UPDATE meta SET value = 'clip-v2' WHERE key = 'diff_format'", durable: false)
    return path
}

/// 目录下名字以 p.sqlite 开头的文件（含快照目录里的），键是相对路径；-shm 不算（打开时重写的共享内存索引）。
private func files(in dir: String) throws -> [String: Data] {
    var out: [String: Data] = [:]
    guard let names = FileManager.default.enumerator(atPath: dir) else { return out }
    for case let name as String in names where name.hasPrefix("p.sqlite") && !name.hasSuffix("-shm") {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dir + "/" + name, isDirectory: &isDir), !isDir.boolValue else { continue }
        out[name] = try Data(contentsOf: URL(fileURLWithPath: dir + "/" + name))
    }
    return out
}

private func backups(_ path: String) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: FormatBackup.directory(for: path)).sorted()
}

/// 复制被调用时的目标路径，按调用顺序。
private final class Targets: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [String] = []
    var all: [String] { lock.withLock { list } }
    /// 记下一个目标，返回这是第几次。
    func add(_ to: String) -> Int { lock.withLock { list.append(to); return list.count } }
}
