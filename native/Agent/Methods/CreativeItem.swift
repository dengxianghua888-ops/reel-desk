import CryptoKit
import Foundation

/// 单个已校验外壳。作品库校验 body；整包格式、限额和安装计划由 S23-D 管。
public struct CreativeItem: Sendable {
    public enum Kind: String, CaseIterable, Sendable { case method, style, assistant, template }

    public let kind: Kind
    public let id: String
    public let definitionVersion = 1
    public let body: JSONValue

    init(kind: Kind, id: String, body: JSONValue) {
        self.kind = kind
        self.id = id
        self.body = Self.normalized(body)
    }

    /// 900、900.0、9e2 是同一个数：能当整数用的小数（见 `JSONValue.intValue`）一律换成整数，摘要、入库、再导出都用换过的。
    private static func normalized(_ value: JSONValue) -> JSONValue {
        switch value {
        case .double: value.intValue.map(JSONValue.int) ?? value
        case .array(let a): .array(a.map(normalized))
        case .object(let o): .object(o.mapValues(normalized))
        default: value
        }
    }

    private var fields: [String: JSONValue] {
        ["kind": .string(kind.rawValue), "id": .string(id), "definitionVersion": .int(Int64(definitionVersion)), "body": body]
    }

    public var contentSHA256: String { Self.sha256(JSONValue.object(fields).data) }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public var json: JSONValue {
        var object = fields
        object["contentSHA256"] = .string(contentSHA256)
        return .object(object)
    }

    public static func decode(_ data: Data) throws -> Self {
        try decode(parseEnvelope(data))
    }

    static func parseEnvelope(_ data: Data, closed: (Int, Int) -> Void = { _, _ in }) throws -> JSONValue {
        guard !data.contains(0), let text = String(data: data, encoding: .utf8) else {
            throw MethodError("UTF-8", "须为无 NUL 的 UTF-8 JSON")
        }
        return try PortableJSON.parseUnambiguous(text, closed: closed)
    }

    /// 调用方先用 PortableJSON 解析整包，避免 JSON 解析时合并重复字段。
    public static func decode(_ json: JSONValue) throws -> Self {
        try decode(json, kinds: [.method, .style, .assistant])
    }

    static func decode(_ json: JSONValue, kinds: Set<Kind>) throws -> Self {
        try MethodFormat.fields(json, ["kind", "id", "definitionVersion", "body", "contentSHA256"])
        guard let kind = json["kind"]?.stringValue.flatMap(Kind.init(rawValue:)), kinds.contains(kind) else {
            throw MethodError("kind", "不支持的创作条目类型")
        }
        guard json["definitionVersion"] == .int(1) else { throw MethodError("definitionVersion", "只支持版本 1") }
        guard let id = json["id"]?.stringValue, !id.isEmpty else { throw MethodError("id", "须为非空字符串") }
        guard let body = json["body"], body.objectValue != nil else { throw MethodError("body", "须为对象") }
        let item = Self(kind: kind, id: id, body: body)
        // 摘要按归一前的写法算也认，写着 900.0 的包照样导得进。
        var written = json.objectValue ?? [:]
        let declared = written.removeValue(forKey: "contentSHA256")?.stringValue
        guard declared == item.contentSHA256 || declared == Self.sha256(JSONValue.object(written).data) else {
            throw MethodError("contentSHA256", "与创作条目的 SHA-256 不符")
        }
        return item
    }

    func requireKind(_ expected: Kind) throws {
        guard kind == expected else { throw MethodError("kind", "应为 \(expected.rawValue) 条目") }
    }

    func requireID(_ expected: String) throws {
        guard id == expected else { throw MethodError("id", "与定义的 id 不符") }
    }
}
