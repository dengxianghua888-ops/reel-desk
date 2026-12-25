import Foundation

/// 一个创作包的结构清单。正文校验与导出可继续消费 items；导入由接收库单独处理。
public enum CreativePackageCodec {
    public struct ManifestEntry: Sendable {
        public let kind: CreativeItem.Kind
        public let id: String
        public let definitionVersion: Int
        public let contentSHA256: String

        fileprivate init(_ item: CreativeItem) {
            kind = item.kind
            id = item.id
            definitionVersion = item.definitionVersion
            contentSHA256 = item.contentSHA256
        }
    }

    public struct Inspection: Sendable {
        public let items: [CreativeItem]
        public let manifest: [ManifestEntry]
    }

    /// 只核对包头、条目外壳和摘要。成功时保留输入数组的顺序。
    public static func inspect(_ bytes: Data) throws -> Inspection {
        guard bytes.count <= 4 * 1024 * 1024 else { throw MethodError("size", "整包不能超过 4 MiB") }
        // 根字段核对过以后，外面有两层的容器只会是 items 的各项。按原始字节量，键序、转义键名和正文里的括号都不影响。
        var largest = 0
        let root = try CreativeItem.parseEnvelope(bytes) { outer, size in if outer == 2 { largest = max(largest, size) } }
        try MethodFormat.fields(root, ["format", "version", "items"])
        guard root["format"] == "editing-agent/creative" else { throw MethodError("format", "须为创作包") }
        guard root["version"] == .int(1) else { throw MethodError("version", "只支持版本 1") }
        guard let entries = root["items"]?.arrayValue else { throw MethodError("items", "须为数组") }
        guard entries.count <= 64 else { throw MethodError("items", "最多 64 项") }
        try checkItemSize(largest)

        let kinds = Set(CreativeItem.Kind.allCases)
        var ids: [CreativeItem.Kind: Set<String>] = [:]
        var items: [CreativeItem] = []
        for entry in entries {
            try checkItemSize(entry.bytes.count)
            let item = try CreativeItem.decode(entry, kinds: kinds)
            guard ids[item.kind, default: []].insert(item.id).inserted else {
                throw MethodError("id", "同类条目 ID 重复")
            }
            items.append(item)
        }
        return Inspection(items: items, manifest: items.map(ManifestEntry.init))
    }

    /// 按 items 的顺序编成一个包。编完用 `inspect` 自查：超限、同类同号都在这里拒绝。
    public static func encode(_ items: [CreativeItem]) throws -> Data {
        let data = JSONValue.object(["format": "editing-agent/creative", "version": 1,
                                     "items": .array(items.map(\.json))]).data
        _ = try inspect(data)
        return data
    }

    private static func checkItemSize(_ count: Int) throws {
        guard count <= MethodFormat.limit else { throw MethodError("item.size", "单项不能超过 256 KiB") }
    }
}
