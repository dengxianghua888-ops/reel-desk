// 助手库里的一个助手：只是数据——名字、角色说明（放进系统提示）、能用哪些工具（白名单）、effort、最多能发的
// 数据范围。跑起来就是 `Assistant` 循环换一套配置（`AssistantConfig(definition:)`），执行者 `agent:<id>`，
// 只进自己的草稿；评审时是 `agent:<id>·评审`（Review.swift）。执行者按不变的 id 记：日志只追加、改不了，
// 改名后旧日志、旧草稿也对得上；显示名从助手库查（`AssistantLibrary.displayName(ofActor:)`）。
//
// 定义从哪来都要过 `validate`：名字、说明不能空；工具只能是已登记的（命令和固定工具）；范围只能是
// `DataScope` 里有的；effort 只能是 low、medium、high、xhigh、max；策划只能用读取工具。不合格就报出哪里不对，
// 不悄悄改。
import Foundation
import Kernel

public struct AssistantDefinition: Codable, Sendable, Equatable {
    enum CodingKeys: String, CodingKey, CaseIterable {
        case id, name, kind, summary, instructions, tools, effort, scopes
    }

    public enum Kind: String, Codable, Sendable, CaseIterable {
        /// 角色助手：按说明剪，改动进草稿、交建议。
        case editor
        /// 评审：只读，逐条出意见；每条意见能试做（Review.swift）。
        case reviewer
        /// 策划：只读，不改工程，出稿子、镜头表、缺口清单，交给编剧和分镜链存起来（Chain.swift）。
        case planner
    }

    /// 库里唯一；内置的以 builtin. 开头，用户确认保存时分配。
    public var id: String
    /// 显示名；可以改，执行者不跟着变。
    public var name: String
    public var kind: Kind
    /// 一句话简介，助手卡上显示。
    public var summary: String
    /// 角色说明：放在系统提示最前面。
    public var instructions: String
    /// 能用的工具（白名单）。
    public var tools: [String]
    public var effort: String
    /// 最多能发给模型的数据范围；每次会话里仍要用户同意。
    public var scopes: [DataScope]

    public init(id: String = "", name: String, kind: Kind, summary: String, instructions: String, tools: [String],
                effort: String = "medium", scopes: [DataScope] = [.projectStructure]) {
        self.id = id
        self.name = name
        self.kind = kind
        self.summary = summary
        self.instructions = instructions
        self.tools = tools
        self.effort = effort
        self.scopes = scopes
    }

    public static let efforts = ["low", "medium", "high", "xhigh", "max"]
    /// 只读的工具：评审本身只能用这些（试做才改，进草稿）。
    public static let readTools = Set(BuiltinTool.all.filter(\.readOnly).map(\.name))

    /// 执行者：`agent:<id>`。没保存的（id 为空）不能跑。
    public var actor: String { "agent:" + id }
    /// 评审和试做的执行者：`agent:<id>·评审`。
    public var reviewActor: String { actor + Self.reviewSuffix }
    public static let reviewSuffix = "·评审"

    /// 从执行者认出助手 id，和是不是评审；不是 agent: 开头的回 nil。组队的执行者（Team.swift）认成出那一版的助手。
    public static func id(ofActor actor: String) -> (id: String, review: Bool)? {
        if let team = TeamActor.parse(actor) { return (team.assistant, false) }
        guard actor.hasPrefix("agent:") else { return nil }
        let rest = String(actor.dropFirst("agent:".count))
        return rest.hasSuffix(reviewSuffix) ? (String(rest.dropLast(reviewSuffix.count)), true) : (rest, false)
    }

    /// 核对一份定义。`registered` 是现在能用的工具名（`AgentTools.list()` 里的）。
    public func validate(registered: Set<String>) throws -> AssistantDefinition {
        var d = self
        d.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        d.instructions = instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        d.summary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        var problems: [String] = []
        if d.name.isEmpty || d.name.count > 40 || d.name.contains(where: \.isNewline) {
            problems.append("名字要有，不超过 40 个字，不能换行")
        }
        if d.instructions.isEmpty || d.instructions.count > 8000 { problems.append("角色说明要有，不超过 8000 个字") }
        let unknown = d.tools.filter { !registered.contains($0) }
        if !unknown.isEmpty { problems.append("这些工具没登记：\(unknown.joined(separator: "、"))") }
        var seen = Set<String>()
        d.tools = d.tools.filter { seen.insert($0).inserted }
        if d.tools.isEmpty { problems.append("至少要能用一个工具") }
        if d.kind == .reviewer, !d.tools.contains(where: Self.readTools.contains) {
            problems.append("评审至少要能用一个读取工具（\(Self.readTools.sorted().joined(separator: "、"))）")
        }
        if d.kind == .planner, case let writes = d.tools.filter({ !Self.readTools.contains($0) }), !writes.isEmpty {
            problems.append("策划只读、不改工程，不能用：\(writes.joined(separator: "、"))")
        }
        if !Self.efforts.contains(d.effort) { problems.append("effort 只能是 \(Self.efforts.joined(separator: "、"))") }
        d.scopes = Array(Set(d.scopes)).sorted()
        guard problems.isEmpty else { throw AssistantLibraryError.invalid(problems) }
        return d
    }

    /// 从模型交来的 JSON 读（submit_assistant 的参数）。字段缺了或类型不对、范围不认识，都报出来。
    public init(json: JSONValue) throws {
        var problems: [String] = []
        func string(_ key: String) -> String {
            guard let s = json[key]?.stringValue else { problems.append("缺 \(key)（字符串）"); return "" }
            return s
        }
        let kind = Kind(rawValue: json["kind"]?.stringValue ?? "")
        if kind == nil { problems.append("kind 只能是 " + Kind.allCases.map(\.rawValue).joined(separator: "、")) }
        let tools = json["tools"]?.arrayValue?.compactMap(\.stringValue)
        if tools == nil { problems.append("缺 tools（字符串数组）") }
        let rawScopes = json["scopes"]?.arrayValue?.compactMap(\.stringValue) ?? []
        let scopes = rawScopes.compactMap(DataScope.init(rawValue:))
        if scopes.count != rawScopes.count {
            problems.append("scopes 只能是 \(DataScope.allCases.map(\.rawValue).joined(separator: "、"))")
        }
        self.init(name: string("name"), kind: kind ?? .editor, summary: json["summary"]?.stringValue ?? "",
                  instructions: string("instructions"), tools: tools ?? [], effort: json["effort"]?.stringValue ?? "medium",
                  scopes: scopes)
        guard problems.isEmpty else { throw AssistantLibraryError.invalid(problems) }
    }

    /// 交定义的工具参数结构（生成定义时给模型）。
    static func schema(registered: Set<String>) -> JSONValue {
        let strings: (String) -> JSONValue = { ["type": "string", "description": .string($0)] }
        return ["type": "object", "required": ["name", "kind", "summary", "instructions", "tools", "effort", "scopes"],
                "additionalProperties": false,
                "properties": [
                    "name": strings("助手名，不超过 40 个字"),
                    "kind": ["type": "string", "enum": .array(Kind.allCases.map { .string($0.rawValue) })],
                    "summary": strings("一句话简介"),
                    "instructions": strings("角色说明：它是谁、按什么标准取舍、怎么做"),
                    "tools": ["type": "array", "items": ["type": "string", "enum": .array(registered.sorted().map { .string($0) })]],
                    "effort": ["type": "string", "enum": .array(efforts.map { .string($0) })],
                    "scopes": ["type": "array", "items": ["type": "string",
                                                          "enum": .array(DataScope.allCases.map { .string($0.rawValue) })]],
                ]]
    }
}

public enum AssistantLibraryError: Error, Equatable, CustomStringConvertible, LocalizedError {
    case invalid([String])
    case duplicateName(String)
    case notFound(String)
    /// 内置的不能改、不能删。
    case builtin(String)
    /// 只有用户能确认保存、删除。
    case notUser(String)
    /// 文件是更新的版本写的：不读也不覆盖。
    case newerFormat(Int)
    case unreadable(String)
    case io(String)
    /// 生成定义没成。
    case notGenerated(String)

    public var description: String {
        switch self {
        case .invalid(let p): return "助手定义不对：" + p.joined(separator: "；")
        case .duplicateName(let n): return "已经有叫「\(n)」的助手了"
        case .notFound(let id): return "没有这个助手：\(id)"
        case .builtin(let n): return "「\(n)」是内置的，不能改也不能删；可以复制一份再改"
        case .notUser(let a): return "只有用户能确认保存或删除助手（这次是 \(a)）"
        case .newerFormat(let v): return "助手库文件是新版本（第 \(v) 版）写的，这个版本读不了，也不会覆盖它"
        case .unreadable(let m): return "助手库文件读不懂：\(m)"
        case .io(let m): return "助手库文件读写失败：\(m)"
        case .notGenerated(let m): return "没生成出助手定义：\(m)"
        }
    }

    public var errorDescription: String? { description }

    init(_ e: StoredFileError) {
        switch e {
        case .newer(let v): self = .newerFormat(v)
        case .unreadable(let m): self = .unreadable(m)
        case .io(let m): self = .io(m)
        }
    }
}

extension AssistantConfig {
    /// 按助手定义配一个循环：说明放在系统提示最前面，接着是用户确认过的规则（`AssistantLibrary.memory(of:)`；
    /// 没确认的候选不在这里，不影响助手），再接上通用规则。
    public init(definition d: AssistantDefinition, rules: [String] = []) {
        self.init()
        system = "你是「\(d.name)」。\(d.instructions)\n\n" + AssistantDefinition.rulesSection(rules) + "通用规则：\n"
            + Assistant.defaultSystem
        actor = d.actor
        name = d.name
        tools = Set(d.tools)
        scopes = Set(d.scopes)
        effort = d.effort
    }
}

extension AssistantDefinition {
    /// 用户确认过的规则，放进系统提示的那一段；没有规则是空的。
    static func rulesSection(_ rules: [String]) -> String {
        rules.isEmpty ? "" : "用户定的规则（照着做）：\n" + rules.map { "- " + $0 }.joined(separator: "\n") + "\n\n"
    }
}

/// 内置的角色助手。也是「从模板复制」的模板。
public enum BuiltinAssistants {
    /// 角色助手能用的编辑命令：内核登记表里的全部命令，减去 `excluded`。内核以后加命令，这里自动带上（一样只进
    /// 草稿，由用户采用）。采用（adopt_draft）、开关自动采用是内核自用命令，不在登记表的清单里，任何助手都没有；
    /// 草稿和撤销重做（`drafting`）单独列，不经这里。
    public static let edits = CommandRegistry.standard.names.filter { excluded[$0] == nil }
    /// 登记了、但不给角色助手直接用的命令，各写原因。
    public static let excluded: [String: String] = [
        "import_asset": "导入素材走 import_media 工具：只认用户给的路径，按同意的范围",
        "relink_asset": "换素材文件是用户的事：原片在哪由用户定",
    ]
    static let drafting = ["undo", "redo", "rebase_draft", "discard_draft"]

    public static let all: [AssistantDefinition] = [
        AssistantDefinition(
            id: "builtin.editor", name: "通用剪辑", kind: .editor, summary: "按你的话剪：放片段、切、删、挪、加字。",
            instructions: "你是一位通用剪辑师。先读工程弄清现状，按用户说的改；拿不准的先问。一组改动做完交一条建议。",
            tools: ["read_project", "read_assets", "read_changes", "read_journal", "read_draft", "read_frame", "import_media",
                    "transcribe", "read_transcript", "delete_words", "propose", "await_review"]
                + edits + drafting,
            scopes: [.projectStructure, .mediaPaths, .frames, .transcripts]),
        AssistantDefinition(
            id: "builtin.pacing", name: "节奏评审", kind: .reviewer, summary: "看节奏：拖沓的段落、太碎的剪切、空档。",
            instructions: "你是节奏评审。看片段长短和衔接：同一画面停太久、剪得太碎、时间线上有空档、开头太慢，"
                + "都是问题。每条意见说清在哪、看到了什么、依据什么、建议怎么改。",
            tools: ["read_project", "read_frame", "read_journal"] + edits + ["undo", "redo"],
            scopes: [.projectStructure, .frames]),
        AssistantDefinition(
            id: "builtin.qc", name: "技术质检", kind: .reviewer, summary: "查技术问题：空档、黑场、文字出画、片段重叠。",
            instructions: "你是技术质检。逐轨查：画面轨上的空档和黑场、文字片段的位置是否出画、片段是否超出素材时长、"
                + "相邻片段衔接是否留了一两帧的缝。只报确实存在的问题，把握不大的标低。",
            tools: ["read_project", "read_frame"] + edits + ["undo", "redo"],
            effort: "low", scopes: [.projectStructure, .frames]),
        writer, storyboarder,
    ]

    /// 编剧和分镜链（Chain.swift）默认用的两个策划。只读，不给 propose。
    public static let writer = AssistantDefinition(
        id: "builtin.writer", name: "编剧", kind: .planner, summary: "按你要做的片子写稿：分段写要说的话，每段大约几秒。",
        instructions: "你是编剧。先读工程看已经有什么，再按用户要做的片子写稿：分段写要说的话（口播、旁白或字幕），"
            + "一段一个意思，标上大约几秒。开头三秒要抓人，结尾说清要观众做什么。",
        tools: ["read_project", "read_journal"], scopes: [.projectStructure])
    public static let storyboarder = AssistantDefinition(
        id: "builtin.storyboard", name: "分镜", kind: .planner, summary: "按稿子出镜头表，对着素材列出缺口。",
        instructions: "你是分镜师。按稿子逐段出镜头：每个镜头要什么画面、多长，画面要能拍到或找到。找素材时只挑真的"
            + "合适的，没有就老实记成缺口，写清缺什么、怎么补拍或找。",
        tools: ["read_project", "read_assets"], scopes: [.projectStructure, .mediaPaths])
}
