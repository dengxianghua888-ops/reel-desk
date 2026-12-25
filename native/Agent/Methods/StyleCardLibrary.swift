import Foundation
import Kernel

/// 作品库的卡片清单。文件缺失时以已校验的内置卡作为初始内容。
public final class StyleCardLibrary: Sendable {
    private static let format = "editing-agent/style-cards"
    private struct File<Cards: Encodable>: Encodable {
        let format = StyleCardLibrary.format
        let version: Int
        let cards: Cards
    }

    // v1 先校验顶层字段才验版本。v2 沿用顶层字段，让旧版按版本拒绝。
    private struct CardLists: Encodable {
        var active: [StyleCardV1]
        /// 导入后未验证且停用，不出现在试做列表。
        var pendingImports: [StyleCardV1] = []
    }

    public let path: String
    private let accountName: String
    private let privateText: [String]
    private let lock = NSLock()

    public init(directory: String, accountName: String = NSUserName()) {
        path = (directory as NSString).appendingPathComponent("style-cards.json")
        self.accountName = accountName
        privateText = [directory, URL(fileURLWithPath: directory).standardizedFileURL.path]
    }

    public func read() throws -> [StyleCardV1] {
        try lock.withLock { try readFile().cards.active }
    }

    public func pendingCreativeImports() throws -> [StyleCardV1] {
        try lock.withLock { try readFile().cards.pendingImports }
    }

    public func exportCreativeItem(_ id: String) throws -> CreativeItem {
        let cards = try lock.withLock { try readFile().cards }
        guard let card = (cards.active + cards.pendingImports).first(where: { $0.id == id }) else {
            throw MethodError("id", "找不到风格卡")
        }
        return try CreativeItem(kind: .style, id: id, body: JSONValue.parse(AtomicFile.encode(card)))
    }

    public func decodeCreativeItem(_ item: CreativeItem) throws -> StyleCardV1 {
        try item.requireKind(.style)
        let card = try decodeCard(item.body)
        try item.requireID(card.id)
        return card
    }

    public func installCreativeItem(_ item: CreativeItem) throws -> StyleCardV1 {
        let card = try decodeCreativeItem(item)
        return try lock.withLock {
            var (cards, onDisk) = try readFile()
            let ids = Set(cards.active.map(\.id) + cards.pendingImports.map(\.id))
            var id = card.id
            while ids.contains(id) { id = "style-" + UUID().uuidString.lowercased() }
            let copy = StyleCardV1(id: id, revision: card.revision, name: card.name, summary: card.summary, preset: card.preset)
            cards.pendingImports.append(copy)
            try writeFile(cards, replacing: onDisk)
            return copy
        }
    }

    /// 先核对在盘版本和内容，坏文件或更新版本原样保留。
    public func write(_ cards: [StyleCardV1]) throws {
        try lock.withLock {
            var (lists, onDisk) = try readFile()
            try checkUnique(cards + lists.pendingImports)
            for card in cards { try card.validated(accountName: accountName, excluding: privateText) }
            lists.active = cards
            try writeFile(lists, replacing: onDisk)
        }
    }

    private func writeFile(_ cards: CardLists, replacing onDisk: Int) throws {
        let version = max(onDisk, cards.pendingImports.isEmpty ? 1 : 2)
        let data = if version == 1 {
            try AtomicFile.encode(File(version: version, cards: cards.active))
        } else {
            try AtomicFile.encode(File(version: version, cards: cards))
        }
        _ = try MethodFormat.text(data)
        if onDisk > 0, version > onDisk {
            do { try FormatBackup.saveBeforeUpgrade(path, oldFormat: "style-cards-v\(onDisk)") }
            catch { throw MethodError("style-cards.json", "升级前留底失败：\(error)") }
        }
        do { try AtomicFile.write(data, to: path) }
        catch { throw MethodError("style-cards.json", "写入失败：\(error)") }
    }

    private func decodeCard(_ body: JSONValue) throws -> StyleCardV1 {
        try StyleCardV1.decode(body, accountName: accountName, excluding: privateText)
    }

    private func readFile() throws -> (cards: CardLists, version: Int) {
        let data: Data
        do {
            let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
            defer { try? handle.close() }
            data = try handle.read(upToCount: MethodFormat.limit + 1) ?? Data()
        } catch CocoaError.fileNoSuchFile {
            return (CardLists(active: [try StyleCardV1.verticalSpeech(accountName: accountName)]), 0)
        } catch {
            throw MethodError("style-cards.json", "读不了风格卡库：\(error.localizedDescription)")
        }
        let json = try MethodFormat.json(MethodFormat.text(data))
        guard json["format"] == .string(Self.format) else { throw MethodError("format", "不是风格卡库") }
        guard case .int(let version)? = json["version"], version > 0 else {
            throw MethodError("version", "风格卡库版本无效")
        }
        guard version <= 2 else { throw MethodError("version", "这是更新的版本写的风格卡库") }
        try MethodFormat.fields(json, ["format", "version", "cards"])
        func cards(_ value: JSONValue?, at field: String) throws -> [StyleCardV1] {
            guard let entries = value?.arrayValue else { throw MethodError(field, "须为卡片数组") }
            return try entries.map(decodeCard)
        }
        let lists: CardLists
        if version == 1 {
            lists = CardLists(active: try cards(json["cards"], at: "cards"))
        } else {
            guard let payload = json["cards"] else { throw MethodError("cards", "缺少卡片清单") }
            try MethodFormat.fields(payload, ["active", "pendingImports"], at: "cards")
            lists = CardLists(active: try cards(payload["active"], at: "cards.active"),
                              pendingImports: try cards(payload["pendingImports"], at: "cards.pendingImports"))
        }
        try checkUnique(lists.active + lists.pendingImports)
        return (lists, Int(version))
    }

    private func checkUnique(_ cards: [StyleCardV1]) throws {
        guard Set(cards.map(\.id)).count == cards.count else { throw MethodError("id", "风格卡库有重复 id") }
    }
}
