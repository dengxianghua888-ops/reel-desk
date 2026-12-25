// 命令协议和命令登记表。改文档只有这一条路（不变量第 4 条）：界面、外接 Agent、应用内助手、方法
// 都通过 `Engine.perform` 提交命令。
//
// 每条命令的 `apply` 先检查、再修改：抛错时文档保持原样。所有不确定的值（新片段 id 等）都放在
// 参数里，所以同一条命令在同一份文档上重放，结果和差异都一样。
//
// 登记表同时是工具清单：每条命令带中文说明、参数的 JSON Schema、能不能撤销（`CommandInfo`），
// Agent 线据此生成工具，不另写一份。
import Foundation

public enum KernelError: Error, Equatable, CustomStringConvertible {
    /// 命令参数不合法，或和当前文档冲突。没有写入任何东西。
    case invalid(String)
    /// 登记表里没有这个命令名。
    case unknownCommand(String)
    /// 库里的内容和预期不符（重放对不上、序号不连续、格式版本不认识）。
    case corrupt(String)
    /// SQLite 报错。
    case sqlite(code: Int32, message: String)
    /// 之前一次失败后内存里的文档已不可信，要重新打开。
    case needsReopen
    /// 读写文件出错（比如升级前留底没成）。库没有改动。
    case io(String)
    /// 草稿已经到了步数上限（`StoreOptions.draftMaxSteps`）：这一步没放进去，草稿不变；先提交再开新的。
    case draftFull(steps: Int)

    public var description: String {
        switch self {
        case .invalid(let m): return "命令不合法：\(m)"
        case .unknownCommand(let n): return "没有登记的命令：\(n)"
        case .corrupt(let m): return "工程库损坏：\(m)"
        case .sqlite(let code, let m): return "SQLite \(code)：\(m)"
        case .needsReopen: return "内存中的文档已不可信，请重新打开工程"
        case .io(let m): return "读写文件出错：\(m)"
        case .draftFull(let n): return "命令不合法：这份草稿已经 \(n) 步，先交上去再开新的"
        }
    }
}

/// 一条可以落日志的编辑命令。
public protocol EditCommand: Codable, Sendable {
    /// 日志里的命令名，登记表里唯一，小写加下划线（`split_clip`）。`undo`、`redo` 留给撤销重做。
    static var name: String { get }
    /// 中文一句话，说这条命令做什么。
    static var summary: String { get }
    /// 中文动作名，四五个字（「分割片段」）：撤销按钮提示「撤销：分割片段」、审阅条、Agent 都用这一处。
    static var action: String { get }
    /// 参数的 JSON Schema 文本，属性名和这条命令编码出的键一一对应。
    static var paramsSchema: String { get }
    /// 能不能撤销。不能撤销的命令不进撤销栈，也不清空重做栈。默认能。
    static var undoable: Bool { get }
    /// 改文档并返回差异。抛错时文档不变。
    func apply(to doc: inout Document) throws -> Diff
}

extension EditCommand {
    public static var undoable: Bool { true }

    public static var info: CommandInfo {
        CommandInfo(name: name, summary: summary, paramsSchema: paramsSchema, undoable: undoable, action: action)
    }
}

/// 一条命令的说明，Agent 线据此生成工具。
public struct CommandInfo: Sendable, Equatable {
    /// 例如 "split_clip"。
    public let name: String
    /// 中文一句话。
    public let summary: String
    /// 参数的 JSON Schema 文本。
    public let paramsSchema: String
    public let undoable: Bool
    /// 中文动作名，例如「分割片段」。
    public let action: String

    public init(name: String, summary: String, paramsSchema: String, undoable: Bool, action: String) {
        self.name = name
        self.summary = summary
        self.paramsSchema = paramsSchema
        self.undoable = undoable
        self.action = action
    }
}

// MARK: - 登记表

/// 命令名 → 解码器和说明。
public struct CommandRegistry: Sendable {
    private struct Entry: Sendable {
        let decode: @Sendable (JSONDecoder, Data) throws -> any EditCommand
        /// 嵌在别的命令参数里时（采用建议的各步）用。
        let nested: @Sendable (Decoder) throws -> any EditCommand
        let info: CommandInfo

        init(_ type: any EditCommand.Type) {
            decode = { decoder, data in try decoder.decode(type, from: data) }
            nested = { try type.init(from: $0) }
            info = type.info
        }
    }

    private let entries: [String: Entry]
    /// 内核自用的命令（采用建议、开关自动采用，见 DraftModel.swift；撤销底线，见 UndoFloor.swift）：能解码、能重放，但不在 `infos` 里，
    /// 也不能按名字从外面提交。
    private let kernelEntries: [String: Entry]
    /// 全部命令的说明，按名字排序。
    public let infos: [CommandInfo]

    /// 撤销、重做占用的日志命令名，不能登记成普通命令。
    static let reserved: Set<String> = ["undo", "redo"]
    /// 解码时从 userInfo 里拿登记表（采用建议要按名字解出各步）。
    static let userInfoKey = CodingUserInfoKey(rawValue: "editing-agent.registry")!

    public init(_ types: [any EditCommand.Type]) {
        let kernel: [any EditCommand.Type] = [AdoptDraft.self, SetAutoAdopt.self, SetUndoFloor.self, RestoreProjectState.self]
        var d: [String: Entry] = [:]
        for type in types {
            precondition(d[type.name] == nil, "命令名重复：\(type.name)")
            precondition(!Self.reserved.contains(type.name), "命令名 \(type.name) 留给撤销重做")
            precondition(!kernel.contains { $0.name == type.name }, "命令名 \(type.name) 留给内核自用")
            d[type.name] = Entry(type)
        }
        entries = d
        kernelEntries = Dictionary(uniqueKeysWithValues: kernel.map { ($0.name, Entry($0)) })
        infos = d.values.map(\.info).sorted { $0.name < $1.name }
    }

    /// 内核自带的命令。
    public static let standard = CommandRegistry([
        ImportAsset.self, RelinkAsset.self, InsertClip.self, SplitClip.self, DeleteClip.self, MoveClip.self,
        TrimClip.self, RippleDelete.self, AddText.self, EditText.self,
        SetTransform.self, SetVolume.self, SetKeyframe.self, RemoveKeyframe.self, SetCanvas.self, SetMask.self,
        RemoveMask.self, SetBlur.self, SetLUT.self, SetTransition.self,
    ])

    public var names: [String] { infos.map(\.name) }

    public func info(_ name: String) -> CommandInfo? { entries[name]?.info }

    /// 命令的中文动作名（内核自用的 adopt_draft 等也认）；没登记返回 nil。
    public func action(_ name: String) -> String? { (entries[name] ?? kernelEntries[name])?.info.action }

    /// 按名字解一条能从外面提交的命令（界面、Agent 走这个）。内核自用的命令名在这里当作没登记。
    public func decode(name: String, params: Data) throws -> any EditCommand {
        try decode(entries[name], name: name, params: params)
    }

    /// 重放用：内核自用的命令也认。
    func decodeForReplay(name: String, params: Data) throws -> any EditCommand {
        try decode(entries[name] ?? kernelEntries[name], name: name, params: params)
    }

    /// 采用建议里的一步：只认能从外面提交、能撤销的命令。
    func decodeStep(name: String, from decoder: Decoder) throws -> any EditCommand {
        guard let entry = entries[name], entry.info.undoable else { throw KernelError.invalid("草稿里不能有 \(name)") }
        return try entry.nested(decoder)
    }

    private func decode(_ entry: Entry?, name: String, params: Data) throws -> any EditCommand {
        guard let entry else { throw KernelError.unknownCommand(name) }
        let decoder = JSONDecoder()
        decoder.userInfo[Self.userInfoKey] = self
        do {
            return try entry.decode(decoder, params)
        } catch {
            throw KernelError.invalid("\(name) 的参数解析失败：\(error)")
        }
    }
}

/// 参数和差异的规范 JSON 编码：键排序，同一个值永远编成同样的字节。
public enum CanonicalJSON {
    public static func encode(_ value: some Encodable) throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try e.encode(value)
    }

    static func string(_ value: some Encodable) throws -> String {
        String(decoding: try encode(value), as: UTF8.self)
    }
}

// MARK: - 参数说明的小工具

/// 拼 JSON Schema 文本：用 JSONSerialization 编码，键排序，转义不会出错。
enum Schema {
    typealias Node = [String: Any]

    /// 对象；`required` 不给就是全部属性都必填。不许多余的属性。
    static func object(_ properties: [String: Node], required: [String]? = nil, description: String? = nil) -> Node {
        var node: Node = ["type": "object", "properties": properties,
                          "required": required ?? properties.keys.sorted(), "additionalProperties": false]
        if let description { node["description"] = description }
        return node
    }

    static func string(_ description: String, minLength: Int = 1) -> Node {
        ["type": "string", "description": description, "minLength": minLength]
    }

    static func integer(_ description: String, minimum: Int64? = nil, maximum: Int64? = nil) -> Node {
        var node: Node = ["type": "integer", "description": description]
        if let minimum { node["minimum"] = minimum }
        if let maximum { node["maximum"] = maximum }
        return node
    }

    /// 时间，整数 flick。
    static func ticks(_ description: String, minimum: Int64? = 0) -> Node {
        integer("\(description)；单位 flick（1/705600000 秒）", minimum: minimum)
    }

    static func boolean(_ description: String) -> Node { ["type": "boolean", "description": description] }

    static func text(_ root: Node) -> String {
        // 只在这里把字典编成文本；内容都是字符串、整数、布尔、数组和字典，编码不会失败。
        let data = try! JSONSerialization.data(withJSONObject: root, options: [.sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }
}
