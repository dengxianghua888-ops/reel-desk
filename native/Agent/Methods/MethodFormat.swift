import Foundation

enum MethodFormat {
    static let limit = 256 * 1024
    typealias Hash = @Sendable (String) -> String

    static func text(_ data: Data) throws -> String {
        guard data.count <= limit else { throw MethodError("size", "不超过 256 KB") }
        // 禁用 JSONSerialization 对 UTF-16 或 UTF-32 的自动识别，也拒绝正文里的裸 NUL。
        guard !data.contains(0), let text = String(data: data, encoding: .utf8) else {
            throw MethodError("UTF-8", "文件必须是无 NUL 的 UTF-8 文本")
        }
        return text
    }

    static func json(_ text: String) throws -> JSONValue {
        try PortableJSON.parseUnambiguous(text)
    }

    static func fields(_ value: JSONValue, _ known: Set<String>, at field: String = "") throws {
        guard let object = value.objectValue else { throw MethodError(field.isEmpty ? "JSON" : field, "应为对象") }
        if let unknown = Set(object.keys).subtracting(known).sorted().first {
            throw MethodError(field.isEmpty ? unknown : field + "." + unknown, "未知字段")
        }
    }

    static func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do { return try JSONDecoder().decode(type, from: data) } catch let error as DecodingError {
            let context: DecodingError.Context
            var missing: [String] = []
            switch error {
            case .keyNotFound(let key, let c): context = c; missing = [key.stringValue]
            case .typeMismatch(_, let c), .valueNotFound(_, let c), .dataCorrupted(let c): context = c
            @unknown default: throw MethodError("JSON", "读不懂")
            }
            let field = (context.codingPath.map(\.stringValue) + missing).joined(separator: ".")
            throw MethodError(field.isEmpty ? "JSON" : field, "字段缺失、类型不对或值不受支持")
        }
    }

    static func portable(_ value: JSONValue, at field: String = "", excluding privateText: [String] = [], account: String = "") throws {
        try PortableText(excluding: privateText, account: account).validate(value, at: field)
    }

    // 只读取常见的单行 name 和 description。保留全文，不解释其他 frontmatter。
    static func skillParts(_ markdown: String) -> (meta: [String: String], body: String) {
        let lines = markdown.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard lines.first == "---", let close = lines.dropFirst().firstIndex(of: "---") else { return ([:], markdown) }
        var meta: [String: String] = [:]
        for line in lines[1..<close] {
            let pair = line.split(separator: ":", maxSplits: 1)
            guard pair.count == 2, ["name", "description"].contains(pair[0]) else { continue }
            let value = pair[1].trimmingCharacters(in: .whitespaces)
            if let quote = value.first, value.count >= 2, (quote == "\"" || quote == "'"), value.last == quote {
                meta[String(pair[0])] = String(value.dropFirst().dropLast())
            } else { meta[String(pair[0])] = value }
        }
        return (meta, lines.dropFirst(close + 1).joined(separator: "\n"))
    }
}
