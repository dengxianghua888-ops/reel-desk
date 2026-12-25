// 助手库的存储：作品库目录下一个文件 assistants.json，不在工程库里，也不进日志。
//
//   {"format": "editing-agent/assistants", "version": 2, "assistants": [<AssistantDefinition>…],
//    "memory": {"<助手 id>": {"rules": [用户确认的规则…], "declined": [拒绝过的候选…]}}}
//
// - 内置助手不存文件，`all()` 里放在前面；创作包助手存放在独立的待验证列表，不进入 `all()`。
// - 自建的三种方式（AssistantMaker.swift）只出 `ProposedAssistant`，`confirm` 由用户确认才保存；记忆的候选
//   （Memory/Preferences.swift）也一样，`confirmRule` 才成为规则。执行者以 agent: 或 auto: 开头的确认不了
//   （和内核「只有用户能采用」一样，这里兜底）。
// - 第 2 版加入 memory（S20 记忆），第 3 版加入 pendingImports（S23 导入）。写时用够用的最低版本，不降级。
//   升版前复用内核的 FormatBackup.saveBeforeUpgrade 留底，留底没成就不改库文件。
// - 读写走 AtomicFile.swift：先写临时文件再改名，返回时已落盘。文件是更新的版本写的、或者读不懂，就报错，不覆盖。
// - 同步读写、文件很小。界面在自己的队列上调（作品库目录可能在外接盘上，等授权时会卡住），不要在 Swift 并发
//   线程池里同步等。
import Foundation
import Kernel

/// 待用户确认的定义。
public struct ProposedAssistant: Sendable, Equatable {
    public enum Origin: Sendable, Equatable {
        /// 从内置模板复制，带模板 id。
        case template(String)
        /// 从一段描述生成。
        case description
        /// 从一次会话存成。
        case session
    }

    public var definition: AssistantDefinition
    public var origin: Origin
    /// 给用户看的说明（比如复制自哪个模板、会话里用过哪些工具）。
    public var notes: [String]

    public init(definition: AssistantDefinition, origin: Origin, notes: [String] = []) {
        self.definition = definition
        self.origin = origin
        self.notes = notes
    }
}

public final class AssistantLibrary: @unchecked Sendable {
    public static let fileName = "assistants.json"
    public static let format = "editing-agent/assistants"
    /// 能读的最高版本。
    public static let version = 3

    public let path: String
    private let registered: Set<String>
    private let portable: PortableText
    private let lock = NSLock()

    /// `directory` 是作品库目录；`registered` 是现在能用的工具名（校验用，取 `AgentTools.list()` 里的）。
    public init(directory: String, registered: Set<String>, accountName: String = NSUserName()) {
        path = (directory as NSString).appendingPathComponent(Self.fileName)
        self.registered = registered
        portable = PortableText(excluding: [directory, URL(fileURLWithPath: directory).standardizedFileURL.path],
                                account: accountName)
    }

    public convenience init(directory: String, tools: AgentTools) {
        self.init(directory: directory, registered: Set(tools.list().compactMap { $0["name"]?.stringValue }))
    }

    /// 内置的加上用户保存的。
    public func all() throws -> [AssistantDefinition] { BuiltinAssistants.all + (try saved()) }

    /// 用户保存的。
    public func saved() throws -> [AssistantDefinition] { try lock.withLock { try read().file.assistants } }

    public func find(_ id: String) throws -> AssistantDefinition? { try all().first { $0.id == id } }

    /// 执行者对回助手的显示名：`agent:<id>` 是名字，`agent:<id>·评审` 是「名字·评审」。删掉了的、不是助手库里的
    /// （比如 agent:assistant、外接 Agent）回 nil，界面照原样显示执行者。
    public func displayName(ofActor actor: String) throws -> String? {
        guard let (id, review) = AssistantDefinition.id(ofActor: actor), let d = try find(id) else { return nil }
        return review ? d.name + AssistantDefinition.reviewSuffix : d.name
    }

    /// 用户确认，保存。再核对一遍（界面上可能改过），名字不能和已有的重；没有 id 就分配一个。
    @discardableResult
    public func confirm(_ proposal: ProposedAssistant, by actor: String) throws -> AssistantDefinition {
        try Self.requireUser(actor)
        var d = try proposal.definition.validate(registered: registered)
        if d.id.isEmpty || d.id.hasPrefix("builtin.") { d.id = "a-" + UUID().uuidString.prefix(8).lowercased() }
        return try update { file in
            guard file.pendingImports?.contains(where: { $0.id == d.id }) != true else {
                throw AssistantLibraryError.invalid(["此助手是停用的导入定义"])
            }
            if BuiltinAssistants.all.contains(where: { $0.name == d.name })
                || file.assistants.contains(where: { $0.name == d.name && $0.id != d.id }) {
                throw AssistantLibraryError.duplicateName(d.name)
            }
            if let i = file.assistants.firstIndex(where: { $0.id == d.id }) { file.assistants[i] = d } else {
                file.assistants.append(d)
            }
            return d
        }
    }

    public func remove(_ id: String, by actor: String) throws {
        try Self.requireUser(actor)
        if let b = BuiltinAssistants.all.first(where: { $0.id == id }) { throw AssistantLibraryError.builtin(b.name) }
        try update { file in
            guard let i = file.assistants.firstIndex(where: { $0.id == id }) else { throw AssistantLibraryError.notFound(id) }
            file.assistants.remove(at: i)
            file.memory?[id] = nil
        }
    }

    // MARK: 创作条目（S23）

    public func pendingCreativeImports() throws -> [AssistantDefinition] {
        try lock.withLock { try read().file.pendingImports ?? [] }
    }

    public func exportCreativeItem(_ id: String) throws -> CreativeItem {
        let file = try lock.withLock { try read().file }
        let definitions = BuiltinAssistants.all + file.assistants + (file.pendingImports ?? [])
        guard let d = definitions.first(where: { $0.id == id }) else { throw AssistantLibraryError.notFound(id) }
        let definition = try JSONValue.parse(AtomicFile.encode(d.validate(registered: registered)))
        let item = CreativeItem(kind: .assistant, id: id, body: ["version": 1, "definition": definition])
        _ = try decodeCreativeItem(item)
        return item
    }

    public func decodeCreativeItem(_ item: CreativeItem) throws -> AssistantDefinition {
        try item.requireKind(.assistant)
        try MethodFormat.fields(item.body, ["version", "definition"], at: "body")
        guard item.body["version"] == .int(1) else { throw MethodError("body.version", "只支持版本 1") }
        guard let json = item.body["definition"] else { throw MethodError("body.definition", "缺少助手定义") }
        try MethodFormat.fields(json, Set(AssistantDefinition.CodingKeys.allCases.map(\.stringValue)), at: "body.definition")
        try portable.validate(json, at: "body.definition")
        let definition = try MethodFormat.decode(AssistantDefinition.self, json.data)
        try item.requireID(definition.id)
        guard definition.id.utf8.count <= 80,
              definition.id.range(of: #"\A[A-Za-z0-9][A-Za-z0-9._+\-]*\z"#, options: .regularExpression) != nil else {
            throw MethodError("id", "须为 1–80 个字母、数字或 . _ + -，以字母或数字开头")
        }
        return try definition.validate(registered: registered)
    }

    public func installCreativeItem(_ item: CreativeItem) throws -> AssistantDefinition {
        var definition = try decodeCreativeItem(item)
        return try update { file in
            var pending = file.pendingImports ?? []
            let ids = Set(BuiltinAssistants.all.map(\.id) + file.assistants.map(\.id) + pending.map(\.id))
            while ids.contains(definition.id) || file.memory?[definition.id] != nil {
                definition.id = "a-" + UUID().uuidString.lowercased()
            }
            pending.append(definition)
            file.pendingImports = pending
            return definition
        }
    }

    // MARK: 记忆（S20）

    /// 这个助手的记忆：用户确认的规则、拒绝过的候选。
    public func memory(of id: String) throws -> AssistantMemory {
        try lock.withLock { try read().file.memory?[id] ?? AssistantMemory() }
    }

    /// 用户确认一条候选：它的话成为这个助手的规则，以后接在角色说明后面（`AssistantConfig(definition:rules:)`）。
    public func confirmRule(_ candidate: Candidate, by actor: String) throws {
        try Self.requireUser(actor)
        try remember(candidate) { m in if !m.rules.contains(candidate.text) { m.rules.append(candidate.text) } }
    }

    /// 用户拒绝一条候选：以后不再提。
    public func declineRule(_ candidate: Candidate, by actor: String) throws {
        try Self.requireUser(actor)
        try remember(candidate) { m in if !m.declined.contains(candidate.key) { m.declined.append(candidate.key) } }
    }

    /// 用户删掉一条已确认的规则。
    public func removeRule(_ text: String, of id: String, by actor: String) throws {
        try Self.requireUser(actor)
        try update { file in file.memory?[id]?.rules.removeAll { $0 == text } }
    }

    private func remember(_ c: Candidate, _ change: (inout AssistantMemory) -> Void) throws {
        guard try find(c.assistant) != nil else { throw AssistantLibraryError.notFound(c.assistant) }
        try update { file in
            var m = file.memory?[c.assistant] ?? AssistantMemory()
            change(&m)
            file.memory = (file.memory ?? [:]).merging([c.assistant: m]) { _, new in new }
        }
    }

    private static func requireUser(_ actor: String) throws {
        if actor.hasPrefix("agent:") || actor.hasPrefix("auto:") { throw AssistantLibraryError.notUser(actor) }
    }

    // MARK: 文件

    struct File: Codable {
        var format = AssistantLibrary.format
        var version = 1
        var assistants: [AssistantDefinition] = []
        /// 第 2 版起有：按助手 id。
        var memory: [String: AssistantMemory]?

        /// 第 3 版起有：未验证且停用的助手，仍然只存定义。
        var pendingImports: [AssistantDefinition]?

        /// 装下这些内容要的最低版本。
        var needed: Int {
            if pendingImports?.isEmpty == false { return 3 }
            return (memory ?? [:]).values.contains { !$0.isEmpty } ? 2 : 1
        }
    }

    /// 读出文件和它的版本；文件不在是空的第 0 版。
    private func read() throws -> (file: File, version: Int) {
        do {
            guard let (v, data) = try AtomicFile.read(path, format: Self.format, maxVersion: Self.version) else {
                return (File(), 0)
            }
            let file = try AtomicFile.decode(File.self, data)
            if let pending = file.pendingImports {
                let active = Set(BuiltinAssistants.all.map(\.id) + file.assistants.map(\.id))
                let ids = Set(pending.map(\.id))
                guard v >= 3, ids.count == pending.count, ids.isDisjoint(with: active),
                      file.memory?.keys.contains(where: ids.contains) != true else {
                    throw StoredFileError.unreadable("待验证助手的版本或 id 无效")
                }
            }
            return (file, v)
        } catch let e as StoredFileError {
            throw AssistantLibraryError(e)
        }
    }

    /// 读、改、写，整段在锁里。写用够用的最低版本，但不降版本；升级前先留底。
    @discardableResult
    private func update<T>(_ change: (inout File) throws -> T) throws -> T {
        try lock.withLock {
            var (file, onDisk) = try read()
            let result = try change(&file)
            file.version = max(onDisk, file.needed)
            if onDisk > 0, file.version > onDisk { try backupBeforeUpgrade(from: onDisk) }
            do { try AtomicFile.write(try AtomicFile.encode(file), to: path) } catch let e as StoredFileError {
                throw AssistantLibraryError(e)
            }
            return result
        }
    }

    private func backupBeforeUpgrade(from version: Int) throws {
        do { try FormatBackup.saveBeforeUpgrade(path, oldFormat: "assistants-v\(version)") } catch {
            throw AssistantLibraryError.io("升版前留底没成，没升级，文件没动：\(error)")
        }
    }
}

/// 一个助手的记忆：用户确认的规则（接在角色说明后面），拒绝过的候选（`Candidate.key`，以后不再提）。
public struct AssistantMemory: Codable, Sendable, Equatable {
    public var rules: [String] = []
    public var declined: [String] = []

    public init(rules: [String] = [], declined: [String] = []) {
        self.rules = rules
        self.declined = declined
    }

    var isEmpty: Bool { rules.isEmpty && declined.isEmpty }
}
