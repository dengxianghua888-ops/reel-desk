import Foundation

/// 定义是可移植的纯文本数据。启用和验证状态只留在本地库。
public struct MethodDefinition: Codable, Sendable, Equatable {
    public struct Parameter: Codable, Sendable, Equatable {
        public let name: String
        public let description: String
        public init(name: String, description: String) {
            self.name = name
            self.description = description
        }
    }

    public struct Source: Codable, Sendable, Equatable {
        public let author, license, origin, version: String
        public init(author: String = "", license: String = "", origin: String = "", version: String) {
            self.author = author
            self.license = license
            self.origin = origin
            self.version = version
        }
    }

    public let formatVersion: Int
    public internal(set) var id, name: String
    public let summary, whenToUse, skillMarkdown: String
    public let tools: [String]
    public let scopes: [DataScope]
    public let parameters: [Parameter]
    public let checklist: [String]
    public let source: Source

    public init(id: String, name: String, summary: String, whenToUse: String, skillMarkdown: String, tools: [String],
                scopes: [DataScope], parameters: [Parameter] = [], checklist: [String] = [], source: Source) {
        formatVersion = 1
        self.id = id
        self.name = name
        self.summary = summary
        self.whenToUse = whenToUse
        self.skillMarkdown = skillMarkdown
        self.tools = tools
        self.scopes = scopes
        self.parameters = parameters
        self.checklist = checklist
        self.source = source
    }

    static let textFields = ["id", "name", "summary", "whenToUse", "skillMarkdown"]
    static let sourceFields = ["author", "license", "origin", "version"]
    static let parameterFields = ["name", "description"]
    static func schema(_ registered: Set<String>) -> JSONValue {
        let string: JSONValue = ["type": "string"]
        func array(_ item: JSONValue) -> JSONValue { ["type": "array", "items": item] }
        func strings(_ keys: [String]) -> [String: JSONValue] {
            Dictionary(uniqueKeysWithValues: keys.map { ($0, string) })
        }
        let properties = strings(textFields).merging([
            "formatVersion": ["type": "integer", "enum": [1]],
            "tools": array(["type": "string", "enum": .array(registered.sorted().map(JSONValue.string))]),
            "scopes": array(["type": "string", "enum": .array(DataScope.allCases.map { .string($0.rawValue) })]),
            "checklist": array(string),
            "parameters": array(BuiltinTool.schema(strings(parameterFields), required: parameterFields)),
            "source": BuiltinTool.schema(strings(sourceFields), required: sourceFields),
        ]) { a, _ in a }
        return BuiltinTool.schema(properties, required: properties.keys.sorted())
    }

    static func checkFields(_ json: JSONValue) throws {
        let fields = Set(textFields + ["formatVersion", "tools", "scopes", "checklist", "parameters", "source"])
        try MethodFormat.fields(json, fields)
        if let source = json["source"] { try MethodFormat.fields(source, Set(sourceFields), at: "source") }
        for (i, p) in (json["parameters"]?.arrayValue ?? []).enumerated() {
            try MethodFormat.fields(p, Set(parameterFields), at: "parameters[\(i)]")
        }
        guard json["formatVersion"] == .int(1) else {
            throw MethodError("formatVersion", "此版本只支持格式 1")
        }
    }

    static func decode(_ json: JSONValue, registered: Set<String>) throws -> Self {
        try checkFields(json)
        return try MethodFormat.decode(Self.self, json.data).validated(registered)
    }

    /// 导入、另存和内置方法用：字段之外查可携文本，不查账户名和作品库目录（自定义方法启用时另查）。
    func validated(_ registered: Set<String>) throws -> Self {
        try checkStored(registered)
        try MethodFormat.portable(try JSONValue.parse(AtomicFile.encode(self)))
        return self
    }

    /// 读本地库只查字段和格式：一条正文没过隐私检查，不该让整个库打不开。
    func checkStored(_ registered: Set<String>) throws {
        guard formatVersion == 1 else { throw MethodError("formatVersion", "此版本只支持格式 1") }
        func token(_ s: String, _ field: String) throws {
            guard s.utf8.count <= 80, s.range(of: #"\A[A-Za-z0-9][A-Za-z0-9._+\-]*\z"#, options: .regularExpression) != nil
            else { throw MethodError(field, "须为 1–80 个字母、数字或 . _ + -，以字母或数字开头") }
        }
        try token(id, "id")
        try token(source.version, "source.version")
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, name.count <= 80,
              !name.contains(where: \.isNewline) else { throw MethodError("name", "须为 1–80 个字，不可换行") }
        let body = MethodFormat.skillParts(skillMarkdown).body
        guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, skillMarkdown.count <= 32_768 else {
            throw MethodError("skillMarkdown", "正文不能为空，全文最多 32768 个字")
        }
        if let unknown = tools.first(where: { !registered.contains($0) }) {
            throw MethodError("tools", "未登记的工具 \(unknown)")
        }
    }
}

public struct MethodError: LocalizedError {
    public let field: String
    public let reason: String
    init(_ field: String, _ reason: String) { self.field = field; self.reason = reason }
    public var errorDescription: String? { "\(field)：\(reason)" }
}
