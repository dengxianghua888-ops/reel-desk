// 创作包装进作品库、读出来、再导出。旧库的三个 JSON 从头到尾不变。
import Agent
import CryptoKit
import Foundation
import Testing

@Suite struct CreativeLibraryTests {
    private static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func library(_ dir: String, tools: Set<String> = ["read_project"], account: String = "private-account") -> CreativeLibrary {
        CreativeLibrary(directory: dir, registered: tools, accountName: account)
    }

    /// 用旧库自己的写入口放一个方法、一个助手，再各导出一条；风格卡取内置的，不写文件。
    private func seed(_ dir: String, tools: [String] = ["read_project"]) throws -> (method: CreativeItem, style: CreativeItem, assistant: CreativeItem) {
        let methods = MethodLibrary(directory: dir, registered: Set(tools), accountName: "private-account",
                                    sha256: { Self.hash(Data($0.utf8)) })
        let method = try methods.saveConfirmed(MethodDefinition(
            id: "", name: "剪辑方法", summary: "摘要", whenToUse: "", skillMarkdown: "先读工程。", tools: ["read_project"],
            scopes: [.projectStructure], source: .init(version: "1")))
        let assistants = AssistantLibrary(directory: dir, registered: Set(tools), accountName: "private-account")
        _ = try assistants.confirm(.init(definition: AssistantDefinition(
            id: "shared", name: "测试助手", kind: .editor, summary: "", instructions: "读工程", tools: tools),
            origin: .description), by: "user")
        return (try methods.exportCreativeItem(method.definition.id),
                try StyleCardLibrary(directory: dir, accountName: "private-account").exportCreativeItem("vertical-speech"),
                try assistants.exportCreativeItem("shared"))
    }

    private func signed(_ kind: String, _ id: String, _ body: JSONValue) -> JSONValue {
        let fields: [String: JSONValue] = ["kind": .string(kind), "id": .string(id), "definitionVersion": 1, "body": body]
        return .object(fields.merging(["contentSHA256": .string(Self.hash(JSONValue.object(fields).data))]) { a, _ in a })
    }

    private func package(_ items: [JSONValue]) -> Data {
        JSONValue.object(["format": "editing-agent/creative", "version": 1, "items": .array(items)]).data
    }

    @Test func aPackageInstallsOnceReadsBackAndExportsTheSameBytes() throws {
        let from = try seed(try scratchDirectory()), to = try scratchDirectory()
        _ = try seed(to)
        let old = try ["methods.json", "assistants.json"].map { try Data(contentsOf: URL(fileURLWithPath: to + "/" + $0)) }
        let template = signed("template", "tile", ["slots": [["id": "左"]], "ratio": 0.1, "big": 1e300])
        let data = package([template, from.assistant.json, from.method.json, from.style.json])

        let receipts = try library(to).importPackage(data)
        #expect(receipts.map(\.kind) == [.template, .assistant, .method, .style])
        #expect(receipts.map(\.originalID) == ["tile", "shared", from.method.id, "vertical-speech"])
        #expect(receipts.map(\.isNew) == [true, true, true, true])
        for (receipt, prefix) in zip(receipts, ["template-", "a-", "method-", "style-"]) {
            #expect(receipt.localID.hasPrefix(prefix) && receipt.localID != receipt.originalID)
        }
        let again = try library(to).importPackage(data)
        #expect(again.map(\.localID) == receipts.map(\.localID))
        #expect(again.map(\.isNew) == [false, false, false, false])

        let (installed, unreadable) = try library(to).items()
        #expect(unreadable.isEmpty && !installed.contains(where: \.enabled))
        #expect(installed.map(\.localID) == receipts.map(\.localID))
        #expect(installed.map(\.item.id) == receipts.map(\.originalID))
        #expect(try CreativePackageCodec.encode(installed.map(\.item)) == data)
        #expect(throws: MethodError.self) { try CreativePackageCodec.encode([from.style, from.style]) }
        try #require(installed.count == 4)
        #expect(installed[0].definition == .template)
        guard case .assistant(let assistant) = installed[1].definition, case .method(let method) = installed[2].definition,
              case .style(let style) = installed[3].definition else {
            Issue.record("类型对不上")
            return
        }
        #expect([assistant.id, method.id, style.id] == receipts.dropFirst().map(\.localID))
        #expect([assistant.name, method.name, style.name] == ["测试助手", "剪辑方法", "竖版口播"])

        try library(to).setEnabled(method.id, true)
        for id in [receipts[0].localID, "missing"] {
            #expect(throws: MethodError.self) { try library(to).setEnabled(id, true) }
        }
        #expect(try library(to).items().installed.map(\.enabled) == [false, false, true, false])
        #expect(try ["methods.json", "assistants.json"].map { try Data(contentsOf: URL(fileURLWithPath: to + "/" + $0)) } == old)
        #expect(!FileManager.default.fileExists(atPath: to + "/style-cards.json"))
    }

    /// 900、900.0、9e2 是同一个数，键序也不算内容：都是同一份，存的和再导出的都是整数写法。
    @Test func oneNumberSpelledDifferentlyInstallsOnce() throws {
        let to = try scratchDirectory()
        let card = try StyleCardLibrary(directory: to, accountName: "private-account").exportCreativeItem("vertical-speech")
        func spelled(_ n: JSONValue, _ zero: JSONValue) throws -> String {
            var body = try #require(card.body.objectValue), preset = try #require(body["preset"]?.objectValue)
            preset["volumePermille"] = n
            body["preset"] = .object(preset)
            let tile: JSONValue = ["slots": [["宽": n]], "zero": zero, "ratio": 0.5, "big": 9e15]
            return String(decoding: package([signed("style", card.id, .object(body)), signed("template", "tile", tile)]), as: UTF8.self)
        }
        let integer = try spelled(900, 0), decimal = try spelled(900.0, -0.0)
        let exponent = decimal.replacingOccurrences(of: "900.0", with: "9e2")
        let reordered = integer.replacingOccurrences(of: #""ratio":0.5,"slots":[{"宽":900}]"#, with: #""slots":[{"宽":900}],"ratio":0.5"#)
        // 正文写小数、摘要按整数写法算：归一后的摘要也认。
        let mixed = integer.replacingOccurrences(of: ":900}", with: ":900.0}")
        #expect(Set([integer, decimal, exponent, reordered, mixed]).count == 5)

        let first = try library(to).importPackage(Data(integer.utf8))
        #expect(first.map(\.isNew) == [true, true])
        for text in [decimal, exponent, reordered, mixed] {
            let again = try library(to).importPackage(Data(text.utf8))
            #expect(again.map(\.localID) == first.map(\.localID) && !again.contains(where: \.isNew), "\(text)")
        }
        #expect(try CreativePackageCodec.encode(library(to).items().installed.map(\.item)) == Data(integer.utf8))

        // 先装小数写法的，存进去、再导出的也是整数写法。
        let other = try scratchDirectory()
        _ = try library(other).importPackage(Data(exponent.utf8))
        #expect(try CreativePackageCodec.encode(library(other).items().installed.map(\.item)) == Data(integer.utf8))
    }

    @Test func oneBadItemRejectsThePackageAndLeavesNoFile() throws {
        let from = try seed(try scratchDirectory()), to = try scratchDirectory()
        func rejects(_ last: JSONValue, _ why: String, at location: SourceLocation = #_sourceLocation) {
            reject(package([from.style.json, last]), why, location)
        }
        func reject(_ data: Data, _ why: String, _ location: SourceLocation = #_sourceLocation) {
            do {
                _ = try library(to).importPackage(data)
                Issue.record("应拒绝 \(why)", sourceLocation: location)
            } catch {
                #expect(error.localizedDescription.contains(why), "\(error)", sourceLocation: location)
            }
        }
        var definition = try #require(from.assistant.body["definition"]?.objectValue)
        definition["tools"] = ["unknown_tool"]
        rejects(signed("assistant", "shared", ["version": 1, "definition": .object(definition)]), "unknown_tool")
        var card = try #require(from.style.body.objectValue)
        card["id"] = "mine"
        card["summary"] = "账号 private-account"
        rejects(signed("style", "mine", .object(card)), "账户名")
        rejects(signed("method", from.method.id, ["method": [:]]), "formatVersion")
        var tile = try #require(signed("template", "tile", [:]).objectValue)
        tile["id"] = "other"
        rejects(.object(tile), "contentSHA256")
        reject(package([]) + Data(repeating: 32, count: 4 << 20), "4 MiB")
        // 同一对象里 é 的两种写法在 Swift 字典里只能留一个，留哪个不定。先后两种次序都按重复字段拒绝，走不到入库。
        for body in [#"{"\u00e9":1,"e\u0301":2}"#, #"{"é":1,"\#("e\u{301}")":2}"#, #"{"e\u0301":2,"\u00e9":1}"#] {
            let text = String(decoding: package([signed("template", "tile", ["占位": 0])]), as: UTF8.self)
            reject(Data(text.replacingOccurrences(of: #"{"占位":0}"#, with: body).utf8), "JSON 字段重复")
        }
        #expect(try library(to).importPackage(package([])).isEmpty)
        #expect(try library(to).items().installed.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: to).isEmpty)
    }

    @Test func oneUnreadableItemDoesNotHideTheOthers() throws {
        let from = try seed(try scratchDirectory(), tools: ["read_project", "renamed_tool"]), to = try scratchDirectory()
        let data = package([from.assistant.json, from.style.json, from.method.json])
        let ids = try library(to, tools: ["read_project", "renamed_tool"]).importPackage(data).map(\.localID)

        // 工具改名：用到它的那条单独报出来，能停用、不能启用。
        let (installed, unreadable) = try library(to).items()
        #expect(installed.map(\.localID) == Array(ids.dropFirst()))
        #expect(unreadable.map(\.localID) == [ids[0]])
        #expect(unreadable.first?.reason.contains("renamed_tool") == true)
        #expect(throws: MethodError.self) { try library(to).setEnabled(ids[0], true) }
        try library(to).setEnabled(ids[0], false)

        // 换了账户名：正文里碰巧有新账户名的，照样读得出。导入时才查。
        let renamed = library(to, tools: ["read_project", "renamed_tool"], account: "剪辑方法")
        #expect(try renamed.items().installed.map(\.localID) == ids)
        #expect(throws: MethodError.self) { try renamed.importPackage(data) }
    }
}
