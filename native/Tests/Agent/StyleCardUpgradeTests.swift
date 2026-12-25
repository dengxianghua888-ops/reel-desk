@testable import Agent
import Darwin
import Foundation
import Testing

@Suite struct StyleCardUpgradeTests {
    @Test func firstPendingImportUpgradesAndBacksUpVersionOne() throws {
        let (library, active, bytes) = try versionOneLibrary()
        let url = URL(fileURLWithPath: library.path)
        let item = try library.exportCreativeItem(active.id)
        let pending = try library.installCreativeItem(item)
        let upgraded = try Data(contentsOf: url)
        #expect(try JSONValue.parse(upgraded)["version"] == 2)
        #expect(try Data(contentsOf: styleBackup(for: url)) == bytes)
        #expect(pending.id != active.id)
        let reopened = StyleCardLibrary(directory: url.deletingLastPathComponent().path)
        #expect(try reopened.read() == [active])
        #expect(try reopened.pendingCreativeImports() == [pending])
        do {
            _ = try readStyleVersionOne(upgraded)
            Issue.record("v1 解码器应拒绝 v2 风格卡库")
        } catch let error as MethodError {
            #expect(error.field == "version" && error.reason == "此版本只支持格式 1")
        }
        try reopened.write([active])
        #expect(try Data(contentsOf: styleBackup(for: url)) == bytes)
        #expect(try reopened.pendingCreativeImports() == [pending])
    }

    @Test func rejectedUpgradePublicationKeepsTheOriginalReadable() throws {
        let (library, active, bytes) = try versionOneLibrary()
        let url = URL(fileURLWithPath: library.path)
        let item = try library.exportCreativeItem(active.id)
        // 允许复制和暂存，让文件最终替换由系统拒绝。
        try #require(chflags(library.path, UInt32(UF_IMMUTABLE)) == 0)
        defer { _ = chflags(library.path, 0) }
        do {
            _ = try library.installCreativeItem(item)
            Issue.record("不可替换的风格卡库应拒绝升级")
        } catch let error as MethodError {
            #expect(error.field == "style-cards.json" && error.reason.hasPrefix("写入失败"))
        }
        let original = try Data(contentsOf: url)
        #expect(original == bytes)
        let backup = try styleBackup(for: url)
        defer { _ = chflags(backup.path, 0) }
        #expect(try Data(contentsOf: backup) == bytes)
        #expect(try readStyleVersionOne(original) == [active])
        #expect(try library.read() == [active])
        #expect(try library.pendingCreativeImports().isEmpty)
    }

    @Test func libraryWithoutPendingImportsKeepsVersionOne() throws {
        let (library, active, bytes) = try versionOneLibrary()
        let url = URL(fileURLWithPath: library.path)
        #expect(try library.pendingCreativeImports().isEmpty)
        #expect(try Data(contentsOf: url) == bytes)
        try library.write([active])
        #expect(try readStyleVersionOne(Data(contentsOf: url)) == [active])
        #expect(!FileManager.default.fileExists(atPath: url.deletingLastPathComponent().appendingPathComponent("backups").path))
    }

    private func versionOneLibrary() throws -> (StyleCardLibrary, StyleCardV1, Data) {
        let library = StyleCardLibrary(directory: try scratchDirectory())
        let builtin = try StyleCardV1.verticalSpeech()
        let active = StyleCardV1(id: "local-style", revision: 2, name: "本地定义", summary: "保留原卡", preset: builtin.preset)
        let card = try JSONValue.parse(JSONEncoder().encode(active))
        let file: JSONValue = ["format": "editing-agent/style-cards", "version": 1, "cards": [card]]
        // 原文件有额外空白，备份必须是原始字节。
        let bytes = file.data + Data("\n".utf8)
        try bytes.write(to: URL(fileURLWithPath: library.path))
        #expect(try readStyleVersionOne(bytes) == [active])
        return (library, active, bytes)
    }

    private func styleBackup(for url: URL) throws -> URL {
        let root = url.deletingLastPathComponent().appendingPathComponent("backups")
        try #require(FileManager.default.fileExists(atPath: root.path), "升版前应创建原文件备份")
        let folders = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        #expect(folders.count == 1)
        let backup = try #require(folders.first { $0.lastPathComponent.hasPrefix("style-cards-v1-") })
        return backup.appendingPathComponent(url.lastPathComponent)
    }

    // 固定主干 v1 读取顺序：先校验顶层字段，再验版本，最后解码卡片。
    private func readStyleVersionOne(_ data: Data) throws -> [StyleCardV1] {
        let json = try MethodFormat.json(MethodFormat.text(data))
        try MethodFormat.fields(json, ["format", "version", "cards"])
        guard json["format"] == .string("editing-agent/style-cards") else { throw MethodError("format", "不是风格卡库") }
        guard json["version"] == .int(1) else { throw MethodError("version", "此版本只支持格式 1") }
        guard let cards = json["cards"]?.arrayValue else { throw MethodError("cards", "须为卡片数组") }
        return try cards.map { try StyleCardV1.decode($0, accountName: NSUserName(), excluding: []) }
    }
}
