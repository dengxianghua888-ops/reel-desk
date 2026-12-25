import Foundation

public enum PortableJSON {
    /// Foundation 会接受尾逗号并合并重复字段。先逐字节走一遍，查括号、层数、尾逗号和重复键，别的语法交给 JSON 解析器。
    /// closed 在每个容器收尾时调用：它外面还有几层，它从开括号到收括号有多少字节。
    public static func parseUnambiguous(
        _ text: String, closed: (_ outer: Int, _ size: Int) -> Void = { _, _ in }
    ) throws -> JSONValue {
        let bytes = Array(text.utf8)
        var stack: [(start: Int, keys: Set<String>)] = []
        var last = 0..<0  // 上一个词元：整个字符串，或者别的一个非空白字节
        var next = 0
        while next < bytes.count {
            let start = next
            next += 1
            switch bytes[start] {
            case UInt8(ascii: " "), UInt8(ascii: "\t"), UInt8(ascii: "\r"), UInt8(ascii: "\n"): continue
            case UInt8(ascii: "\""):
                while next < bytes.count, bytes[next] != UInt8(ascii: "\"") {
                    next += bytes[next] == UInt8(ascii: "\\") ? 2 : 1  // 反斜杠连它后面那个字节一起跳过
                }
                next = min(next + 1, bytes.count)
            case UInt8(ascii: "{"), UInt8(ascii: "["):
                stack.append((start, []))
                if stack.count > 32 { throw MethodError("JSON", "嵌套过深") }
            case UInt8(ascii: "}"), UInt8(ascii: "]"):
                if bytes[last].last == UInt8(ascii: ",") { throw MethodError("JSON", "不允许尾逗号") }
                guard let container = stack.popLast() else { throw MethodError("JSON", "语法错误") }
                closed(stack.count, next - container.start)
            case UInt8(ascii: ":"):
                guard !stack.isEmpty, let key = (try? JSONValue.parse(bytes[last]))?.stringValue else {
                    throw MethodError("JSON", "对象键无效")
                }
                guard stack[stack.count - 1].keys.insert(key).inserted else { throw MethodError(key, "JSON 字段重复") }
            default: break
            }
            last = start..<next
        }
        do { return try JSONValue.parse(bytes) } catch { throw MethodError("JSON", "语法错误") }
    }
}

/// Shared path, bookmark and local account checks for portable exports.
public struct PortableText: Sendable {
    private let privateText: [String]
    private let account: String

    public init(excluding privateText: [String] = [], account: String = "") {
        self.privateText = privateText
        self.account = account
    }

    /// 逐个解 %XX；正文里孤立的 % 原样保留，不能让它关掉后面的解码。
    private static func percentDecoded(_ text: String) -> String {
        var input = Array(text.utf8)[...]
        var bytes: [UInt8] = []
        while let byte = input.popFirst() {
            let hex = input.prefix(2)
            if byte == UInt8(ascii: "%"), hex.count == 2, hex.allSatisfy({ Character(UnicodeScalar($0)).isHexDigit }),
               let value = UInt8(String(decoding: hex, as: UTF8.self), radix: 16) {
                bytes.append(value)
                input = input.dropFirst(2)
            } else {
                bytes.append(byte)
            }
        }
        let lenient = String(decoding: bytes, as: UTF8.self)
        // 整段严格解不开时原文也一起查：逐个解码不能让原文里本来认得出的内容消失。
        return text.removingPercentEncoding == nil ? lenient + "\n" + text : lenient
    }

    /// 保留目录和原有的几个起点（开头、空白、引号、括号、等号、小于号）在整段里查，网址里也算。
    /// 后补的起点（冒号、逗号、分号、句号、顿号）只认斜杠后接 ASCII，并且先挖掉网址到 ? 或 # 为止。
    /// 已知限制：网址路径里跟在这些标点后的非保留目录路径不拦。
    private static func containsLocalPath(_ raw: String, decoded: String) -> Bool {
        let reserved = #"/Users/|/Volumes/|~/|file://|/private/(?:tmp|var|etc)/|/var/folders/"#
        let rooted = #"(?:^|[\s`"'(=<])/(?!/)[^/\s`"'<>)]"#
        if decoded.range(of: reserved + "|" + rooted, options: [.regularExpression, .caseInsensitive]) != nil {
            return true
        }
        // 在原文上挖网址：网址里转义的中文标点不能把它提前截断。参数和片段留下照普通文字查。
        let prose = percentDecoded(raw.replacingOccurrences(
            of: #"https?://[^\s<>"'`?#，。；：、！？（）【】《》「」『』“”‘’…)\]}]*"#, with: " ",
            options: [.regularExpression, .caseInsensitive]))
        // 半角句点只在不像 ./ 和 ../ 的相对路径时算起点。
        let added = #"(?:[:：,，;；。、]|[^\s.(\[/`"'=<:：,，;；。、]\.)/(?=[A-Za-z0-9._])"#
        return prose.range(of: added, options: .regularExpression) != nil
    }

    public func validate(_ value: JSONValue, at field: String = "") throws {
        switch value {
        case .object(let object):
            for (key, child) in object {
                try validate(child, at: field.isEmpty ? key : field + "." + key)
            }
        case .array(let values):
            for (i, child) in values.enumerated() { try validate(child, at: "\(field)[\(i)]") }
        case .string(let text):
            let decoded = Self.percentDecoded(text)
            if Self.containsLocalPath(text, decoded: decoded) {
                throw MethodError(field, "含本机路径")
            }
            if decoded.range(of: #"\$(?:HOME(?![A-Za-z0-9_])|\{HOME\})|keychain:|钥匙串[:：]"#,
                             options: [.regularExpression, .caseInsensitive]) != nil {
                throw MethodError(field, "含本机 HOME 或钥匙串引用")
            }
            if decoded.range(of: #"(?:^|[^A-Za-z0-9+/])(?:Ym9va[w-z]|YWxpc[w-z])[A-Za-z0-9+/=]{26,}"#,
                             options: .regularExpression) != nil {
                throw MethodError(field, "含本机文件书签")
            }
            let containsAccount = !account.isEmpty && decoded.range(of:
                "(?<![A-Za-z0-9_-])\(NSRegularExpression.escapedPattern(for: account))(?![A-Za-z0-9_-])",
                options: [.regularExpression, .caseInsensitive]) != nil
            if containsAccount || privateText.contains(where: { !$0.isEmpty && decoded.localizedCaseInsensitiveContains($0) }) {
                throw MethodError(field, "含本机账户名或作品库路径")
            }
        default: break
        }
    }
}
