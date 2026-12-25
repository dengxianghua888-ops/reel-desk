// 往外发之前问用户同意。助手每次给模型发请求，发的是：用户自己打的话（不用问）、系统提示和工具清单（固定的，
// 不含工程数据）、以及工具结果——工程数据只从工具结果里出去。所以每个工具结果放进对话之前，先算它属于哪些
// 范围；本次会话还没同意过的范围先问 `ConsentGate`（界面实现）；没同意的部分不发，换成一句「用户没同意」
// 告诉模型。
//
// 范围怎么算：
// - 画面截图：结果里有图片块。
// - 素材路径：结构化结果里任何一层有非空的 path 或 bookmark（素材登记、导出成片的路径，文件书签里也有路径），
//   或者文字里出现了工程和助手草稿里登记过的素材路径（报错说明里常带路径）。
// - 工程结构：其余一切（轨道、片段、文字、日志里的命令和参数、差异），工具结果都算。
// - 文字稿：转写和读文字稿这两个工具（`TranscriptTools.names`）的结果，按工具名认。
// 没同意素材路径：这些字段的值、文字里的这些路径换成占位，其余照发。没同意画面：去掉图片块。没同意工程结构
// 或文字稿：整个结果不发（工具已经执行了，模型只知道结果没发）。
import Foundation

public enum DataScope: String, Codable, Sendable, CaseIterable, Comparable {
    /// 轨道、片段、文字、日志里的命令和参数。
    case projectStructure = "project_structure"
    /// 素材和成片在本机的路径（含文件书签）。
    case mediaPaths = "media_paths"
    /// 画面截图。
    case frames
    /// 文字稿（转写状态和逐词文字）。
    case transcripts

    public var title: String {
        switch self {
        case .projectStructure: return "工程结构"
        case .mediaPaths: return "素材路径"
        case .frames: return "画面截图"
        case .transcripts: return "文字稿"
        }
    }

    public static func < (a: DataScope, b: DataScope) -> Bool {
        allCases.firstIndex(of: a)! < allCases.firstIndex(of: b)!
    }
}

/// 界面实现：问用户这些范围的数据能不能发给模型服务，返回同意了的那些（没返回的就不发）。只会问本次会话里
/// 还没同意过的范围；界面可以记住「以后都同意」，下次直接返回。
public protocol ConsentGate: Sendable {
    func request(_ scopes: Set<DataScope>) async -> Set<DataScope>
}

enum Outbound {
    static let placeholder = "（用户没同意发送素材路径）"

    /// 工具 `tool` 的结果里有哪些范围的数据。`knownPaths` 是登记过的素材路径，用来认出文字里的路径。
    static func scopes(of result: ToolResult, tool: String, knownPaths: [String]) -> Set<DataScope> {
        var s: Set<DataScope> = [.projectStructure]
        if TranscriptTools.names.contains(tool) { s.insert(.transcripts) }
        if result.content.contains(where: { $0["type"] == "image" }) { s.insert(.frames) }
        if let structured = result.structured, hasPath(structured) { s.insert(.mediaPaths) }
        let texts = result.content.compactMap { $0["text"]?.stringValue }
        if knownPaths.contains(where: { p in texts.contains { $0.contains(p) } }) { s.insert(.mediaPaths) }
        return s
    }

    /// 按同意了的范围，把工具结果做成发给模型的 tool_result 块。
    static func toolResult(id: String, _ result: ToolResult, tool: String, allowed: Set<DataScope>,
                           knownPaths: [String]) -> JSONValue {
        let whole: [DataScope] = TranscriptTools.names.contains(tool) ? [.projectStructure, .transcripts] : [.projectStructure]
        if let scope = whole.first(where: { !allowed.contains($0) }) {
            return ContentBlock.toolResult(id: id, content: [ContentBlock.text(
                "这个工具已经执行，但结果属于「\(scope.title)」，用户没同意发给模型，所以没有发送。不要再要这类数据，"
                    + "换别的办法或问用户。")], isError: true)
        }
        var blocks: [JSONValue] = []
        for block in result.content {
            switch block["type"]?.stringValue {
            case "image":
                guard allowed.contains(.frames) else {
                    blocks.append(ContentBlock.text("（画面截图：用户没同意发给模型）"))
                    continue
                }
                blocks.append(ContentBlock.image(base64: block["data"]?.stringValue ?? "",
                                          mimeType: block["mimeType"]?.stringValue ?? "image/png"))
            case "text":
                var text = block["text"]?.stringValue ?? ""
                if !allowed.contains(.mediaPaths) {
                    // 有结构化结果时文字块就是它的 JSON：去掉路径字段后重新写；再把文字里认得出的路径换掉。
                    if let structured = result.structured { text = stripPaths(structured).text }
                    for p in knownPaths { text = text.replacingOccurrences(of: p, with: placeholder) }
                }
                blocks.append(ContentBlock.text(text))
            default:
                continue
            }
        }
        return ContentBlock.toolResult(id: id, content: blocks, isError: result.isError)
    }

    static func hasPath(_ v: JSONValue) -> Bool {
        switch v {
        case .object(let o):
            return o.contains { (k, x) in (isPathKey(k) && x.stringValue?.isEmpty == false) || hasPath(x) }
        case .array(let a):
            return a.contains(where: hasPath)
        default:
            return false
        }
    }

    static func stripPaths(_ v: JSONValue) -> JSONValue {
        switch v {
        case .object(let o):
            var out: [String: JSONValue] = [:]
            for (k, x) in o {
                out[k] = isPathKey(k) && x.stringValue?.isEmpty == false ? .string(placeholder) : stripPaths(x)
            }
            return .object(out)
        case .array(let a):
            return .array(a.map(stripPaths))
        default:
            return v
        }
    }

    private static func isPathKey(_ k: String) -> Bool { k == "path" || k == "bookmark" }
}
