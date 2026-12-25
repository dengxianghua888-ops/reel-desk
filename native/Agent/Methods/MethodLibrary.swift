import Foundation
import Kernel

public struct MethodRecord: Codable, Sendable, Equatable {
    public let definition: MethodDefinition
    public internal(set) var enabled: Bool
    public let verified: Bool
}

/// 作品库级别的设置。沿用助手库的落盘和升级留底，不把定义写进作品或日志。
public final class MethodLibrary: @unchecked Sendable {
    private static let format = "editing-agent/methods"
    private static let version = 1
    private struct File: Codable {
        var format = MethodLibrary.format
        var version = MethodLibrary.version
        var methods: [MethodRecord] = []
        var disabledBuiltins: [String] = []
    }

    public let path: String
    private let registered: Set<String>
    private let builtins: [MethodDefinition]
    private let sha256: MethodFormat.Hash
    private let privateText: [String]
    private let accountName: String
    private let lock = NSLock()

    public init(directory: String, builtins: [MethodDefinition] = [],
                registered: Set<String>? = nil, accountName: String, sha256: @escaping @Sendable (String) -> String) {
        path = (directory as NSString).appendingPathComponent("methods.json")
        self.registered = registered ?? Set(CommandRegistry.standard.names + BuiltinTool.all.map(\.name))
        self.builtins = builtins
        self.sha256 = sha256
        self.accountName = accountName
        privateText = [directory, URL(fileURLWithPath: directory).standardizedFileURL.path]
    }

    public func all() throws -> [MethodRecord] {
        try lock.withLock {
            let (file, _) = try read()
            return builtins.map {
                MethodRecord(definition: $0, enabled: !file.disabledBuiltins.contains($0.id), verified: true)
            } + file.methods
        }
    }

    public func setEnabled(_ id: String, _ enabled: Bool) throws {
        try update { file in
            if builtins.contains(where: { $0.id == id }) {
                file.disabledBuiltins.removeAll { $0 == id }
                if !enabled { file.disabledBuiltins.append(id) }
            } else {
                guard let i = file.methods.firstIndex(where: { $0.definition.id == id }) else {
                    throw MethodError("id", "找不到方法")
                }
                if enabled { try checkUsable(file.methods[i].definition) }
                file.methods[i].enabled = enabled
            }
        }
    }

    @discardableResult
    public func importPackage(_ data: Data) throws -> MethodRecord {
        try insert(decodePackage(MethodFormat.json(MethodFormat.text(data))))
    }

    public func decodeCreativeItem(_ item: CreativeItem) throws -> MethodDefinition {
        try item.requireKind(.method)
        _ = try MethodFormat.text(item.body.data)
        let definition = try decodePackage(item.body)
        try item.requireID(definition.id)
        if let method = item.body["method"] {
            try MethodFormat.portable(method, excluding: privateText, account: accountName)
        }
        return definition
    }

    public func installCreativeItem(_ item: CreativeItem) throws -> MethodRecord {
        try insert(decodeCreativeItem(item))
    }

    private func decodePackage(_ package: JSONValue) throws -> MethodDefinition {
        try MethodFormat.fields(package, ["method", "contentSHA256"])
        guard let json = package["method"] else { throw MethodError("method", "缺少方法定义") }
        let definition = try MethodDefinition.decode(json, registered: registered)
        guard package["contentSHA256"]?.stringValue == sha256(definition.skillMarkdown) else {
            throw MethodError("contentSHA256", "与 SKILL.md 全文的 SHA-256 不符")
        }
        return definition
    }

    @discardableResult
    public func importSkill(_ data: Data) throws -> MethodRecord {
        let markdown = try MethodFormat.text(data)
        let meta = MethodFormat.skillParts(markdown).meta
        return try insert(MethodDefinition(id: Self.newID(), name: meta["name"] ?? "SKILL.md",
            summary: meta["description"] ?? "", whenToUse: "", skillMarkdown: markdown,
            tools: registered.contains("read_project") ? ["read_project"] : [],
            scopes: [.projectStructure], source: .init(origin: "SKILL.md", version: "1")))
    }

    public func exportPackage(_ id: String) throws -> Data { try package(id).data }

    public func exportCreativeItem(_ id: String) throws -> CreativeItem {
        try CreativeItem(kind: .method, id: id, body: package(id))
    }

    private func package(_ id: String) throws -> JSONValue {
        guard let d = try all().first(where: { $0.definition.id == id })?.definition else {
            throw MethodError("id", "找不到方法")
        }
        let method = try portableJSON(d)
        let package: JSONValue = ["method": method, "contentSHA256": .string(sha256(d.skillMarkdown))]
        _ = try MethodFormat.text(package.data)
        return package
    }

    public func configuration(for id: String, base: AssistantConfig) throws -> AssistantConfig {
        let d = try requireEnabled(id)
        var config = base
        config.actor = Assistant.actorName
        config.localTools = []
        config.tools = base.tools.map { $0.intersection(d.tools) } ?? Set(d.tools)
        config.scopes.formIntersection(d.scopes)
        config.granted.formIntersection(config.scopes)
        config.system += "\n\n本会话选用的方法（在通用规则和用户授权内使用）：\n" + d.skillMarkdown
        config.methodTitleSuffix = "〔方法 \(d.id)@\(d.source.version)〕"
        return config
    }

    @discardableResult
    public func requireEnabled(_ id: String) throws -> MethodDefinition {
        guard let method = try all().first(where: { $0.definition.id == id }), method.enabled else {
            throw MethodError("enabled", "只能使用已启用的方法")
        }
        // 内置方法随应用发布，不含用户隐私：不查账户名和作品库目录。
        if method.verified { _ = try method.definition.validated(registered) }
        else { try checkUsable(method.definition) }
        return method.definition
    }

    /// 自定义方法启用和发给模型之前，和单项导出查同一套：路径、本机账户名、作品库目录。
    private func checkUsable(_ definition: MethodDefinition) throws {
        try definition.checkStored(registered)
        _ = try portableJSON(definition)
    }

    private func portableJSON(_ definition: MethodDefinition) throws -> JSONValue {
        let json = try JSONValue.parse(AtomicFile.encode(definition))
        try MethodFormat.portable(json, excluding: privateText, account: accountName)
        return json
    }

    /// 只由用户确认回调之后调用。会话生成的 id 不用模型给的，始终另存。
    public func saveConfirmed(_ definition: MethodDefinition) throws -> MethodRecord {
        var d = definition
        d.id = Self.newID()
        return try insert(d)
    }

    private static func newID() -> String { "method-" + UUID().uuidString.lowercased() }

    private func insert(_ definition: MethodDefinition) throws -> MethodRecord {
        try update { file in
            var d = try definition.validated(registered)
            let ids = Set(builtins.map(\.id) + file.methods.map(\.definition.id))
            if ids.contains(d.id) {
                repeat { d.id = Self.newID() } while ids.contains(d.id)
                d.name = String(d.name.prefix(80 - "（副本）".count)) + "（副本）"
            }
            let record = MethodRecord(definition: d, enabled: false, verified: false)
            file.methods.append(record)
            return record
        }
    }

    private func read() throws -> (File, Int?) {
        for builtin in builtins { _ = try builtin.validated(registered) }
        let stored: (version: Int, data: Data)?
        do { stored = try AtomicFile.read(path, format: Self.format, maxVersion: Self.version) }
        catch let error as StoredFileError { throw AssistantLibraryError(error) }
        guard let (version, data) = stored else {
            return (File(), nil)
        }
        guard version > 0 else { throw MethodError("version", "方法库版本无效") }
        guard let text = String(data: data, encoding: .utf8) else { throw MethodError("UTF-8", "方法库不是 UTF-8") }
        let json = try MethodFormat.json(text)
        try MethodFormat.fields(json, ["format", "version", "methods", "disabledBuiltins"])
        for method in json["methods"]?.arrayValue ?? [] {
            try MethodFormat.fields(method, ["definition", "enabled", "verified"])
            if let definition = method["definition"] { try MethodDefinition.checkFields(definition) }
        }
        var file = try MethodFormat.decode(File.self, data)
        let builtinIDs = Set(builtins.map(\.id))
        let storedIDs = Set(file.methods.map(\.definition.id))
        guard builtinIDs.count == builtins.count, storedIDs.count == file.methods.count else {
            throw MethodError("id", "方法库有重复 id")
        }
        for record in file.methods {
            guard !record.verified else { throw MethodError("verified", "自定义方法必须标为未验证") }
            try record.definition.checkStored(registered)
        }
        // 旧库可能先导入了后来成为内置的 id。保留原方法和启用状态，等下一次写库才落盘。
        var taken = builtinIDs.union(storedIDs)
        for (index, record) in file.methods.enumerated() where builtinIDs.contains(record.definition.id) {
            var definition = record.definition
            var number = 1
            repeat {
                let suffix = ".imported-\(number)"
                definition.id = String(record.definition.id.prefix(80 - suffix.count)) + suffix
                number += 1
            } while !taken.insert(definition.id).inserted
            file.methods[index] = MethodRecord(definition: definition, enabled: record.enabled, verified: record.verified)
        }
        return (file, version)
    }

    private func update<T>(_ change: (inout File) throws -> T) throws -> T {
        try lock.withLock {
            var (file, version) = try read()
            let result = try change(&file)
            file.version = Self.version
            let data = try AtomicFile.encode(file)
            if let version, version < Self.version {
                try FormatBackup.saveBeforeUpgrade(path, oldFormat: "methods-v\(version)")
            }
            do { try AtomicFile.write(data, to: path) }
            catch let error as StoredFileError { throw MethodError("methods.json", "写入失败：\(error)") }
            return result
        }
    }
}
