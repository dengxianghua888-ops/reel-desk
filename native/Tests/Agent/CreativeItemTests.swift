import Agent
import CryptoKit
import Foundation
import Testing

@Suite struct CreativeItemTests {
    // 第二项是解出来的内容。转义那组每个单位是 \\ 加 \"，引号前的反斜杠有奇有偶。
    @Test(arguments: [("a", "a"), ("剪", "剪"), ("😀", "😀"), (#"\\\""#, #"\""#)])
    func longStringsAreReadAndDuplicatesAfterThemAreRejected(unit: String, decoded: String) throws {
        let count = 400_000
        let head = #" {"长":""# + String(repeating: unit, count: count) + #"","k":1"#
        let expected: JSONValue = ["长": .string(String(repeating: decoded, count: count)), "k": 1]
        let same = try PortableJSON.parseUnambiguous(head + "\r\n}\t") == expected
        #expect(same)
        rejects("k：JSON 字段重复") { _ = try PortableJSON.parseUnambiguous(head + #","\u006b":2}"#) }
    }

    @Test func structureErrorsKeepTheirWording() throws {
        let nested = { String(repeating: "[", count: $0) + String(repeating: "]", count: $0) }
        #expect(try PortableJSON.parseUnambiguous(nested(32)).data == Data(nested(32).utf8))
        #expect(try PortableJSON.parseUnambiguous(#"{"a":"\",}","b":"]\\"}"#) == ["a": "\",}", "b": "]\\"])
        for (text, message) in [
            (nested(33), "JSON：嵌套过深"), ("[1 ,\n]", "JSON：不允许尾逗号"), (#"{"a":{},}"#, "JSON：不允许尾逗号"),
            ("{1:2}", "JSON：对象键无效"), (#"{"a":{"b":1,"b":2}}"#, "b：JSON 字段重复"),
            (#"{"a":"\\","b":1,"b":2}"#, "b：JSON 字段重复"),
            ("[1", "JSON：语法错误"), ("[]]", "JSON：语法错误"), ("[}", "JSON：语法错误"), (#"["a\"]"#, "JSON：语法错误")
        ] {
            rejects(message) { _ = try PortableJSON.parseUnambiguous(text) }
        }
    }

    @Test func aLongFieldDoesNotLockTheMethodLibrary() throws {
        let dir = try scratchDirectory()
        let other = try methods(dir).importPackage(methodPackage().data)
        let long = try methods(dir).saveConfirmed(MethodDefinition(
            id: "long", name: "长说明", summary: "", whenToUse: String(repeating: "剪", count: 143_000),
            skillMarkdown: "正文", tools: ["read_project"], scopes: [.projectStructure], source: .init(version: "1")))
        #expect(try methods(dir).all() == [other, long])
        try methods(dir).setEnabled(other.definition.id, true)
        #expect(try methods(dir).all().map(\.enabled) == [true, false])
    }

    @Test func pendingAssistantsInVersionThreeStayOutOfTheActiveList() throws {
        let directory = try scratchDirectory()
        let library = AssistantLibrary(directory: directory, registered: ["read_project"])
        let local: JSONValue = ["id": "local", "name": "本地", "kind": "editor", "summary": "",
                                "instructions": "读工程", "tools": ["read_project"], "effort": "medium", "scopes": []]
        var pending = try #require(local.objectValue)
        pending["id"] = "pending"
        let file: JSONValue = ["format": "editing-agent/assistants", "version": 3,
                               "assistants": [local], "pendingImports": .array([.object(pending)])]
        try file.data.write(to: URL(fileURLWithPath: library.path))
        #expect((try? library.saved().map(\.id)) == ["local"], "应能读新版库并且只列出本地助手")
        do {
            #expect(try library.find("pending") == nil)
        } catch {
            Issue.record("应能读新版助手库：\(error)")
        }
    }
}

extension CreativeItemTests {
    private static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func methods(_ dir: String) -> MethodLibrary {
        MethodLibrary(directory: dir, registered: ["read_project"], accountName: "private-account",
                      sha256: { Self.hash(Data($0.utf8)) })
    }

    private func assistants(_ dir: String) -> AssistantLibrary {
        AssistantLibrary(directory: dir, registered: ["read_project"], accountName: "private-account")
    }

    private var markdown: String { "---\r\nname: portable-method\r\ndescription: 方法摘要\r\n---\r\n先读工程。" }

    private func methodPackage() -> JSONValue {
        [
            "method": ["formatVersion": 1, "id": "portable-method", "name": "剪辑方法", "summary": "方法摘要",
                       "whenToUse": "", "skillMarkdown": .string(markdown), "tools": ["read_project"],
                       "scopes": ["project_structure"], "parameters": [], "checklist": [],
                       "source": ["author": "", "license": "", "origin": "", "version": "1"]],
            "contentSHA256": "ae4ed46284275cb998944e2d5e9163f0912ba83aa2afe21e8cefbbca5cd41961",
        ]
    }

    @Test func methodRoundTripsWithTheExistingStandaloneBodyAndHash() throws {
        let from = methods(try scratchDirectory())
        let toDir = try scratchDirectory()
        let to = methods(toDir)
        let legacy = methodPackage()
        let original = try from.importPackage(legacy.data)
        let loose = try from.importSkill(Data(markdown.utf8))
        #expect(loose.definition.skillMarkdown == markdown)
        #expect(try JSONValue.parse(from.exportPackage(loose.definition.id))["contentSHA256"] == legacy["contentSHA256"])
        try from.setEnabled(original.definition.id, true)
        let exported = try from.exportCreativeItem(original.definition.id)
        #expect(exported.body.data == legacy.data)
        #expect(try from.exportPackage(original.definition.id) == legacy.data)
        let installed = try to.installCreativeItem(CreativeItem.decode(exported.json.data))
        #expect(!installed.enabled && !installed.verified)
        #expect(try methods(toDir).all() == [installed])
        #expect(try methods(toDir).exportCreativeItem(installed.definition.id).json.data == exported.json.data)

        let changed = with("summary", "副本的新摘要", in: try #require(legacy["method"]))
        let copyItem = try CreativeItem.decode(signed(with("body", with("method", changed, in: legacy), in: exported.json)))
        let copy = try to.installCreativeItem(copyItem)
        #expect(copy.definition.id != installed.definition.id)
        #expect(copy.definition.summary == "副本的新摘要")
        #expect(try to.all().contains(installed))
    }

    @Test func styleRoundTripsWithoutMakingReceivedCardsAvailableForTrials() throws {
        let from = StyleCardLibrary(directory: try scratchDirectory(), accountName: "private-account")
        let toDir = try scratchDirectory()
        let to = StyleCardLibrary(directory: toDir, accountName: "private-account")
        let builtin = try StyleCardV1.verticalSpeech(accountName: "private-account")
        let card = StyleCardV1(id: "shared-style", revision: 4, name: "分享风格", summary: "稍短的标题", preset: builtin.preset)
        try from.write([builtin, card])
        let exported = try from.exportCreativeItem(card.id)
        #expect(exported.body == (try JSONValue.parse(JSONEncoder().encode(card))))
        #expect(try to.installCreativeItem(CreativeItem.decode(exported.json.data)) == card)
        let reopened = StyleCardLibrary(directory: toDir, accountName: "private-account")
        #expect(try reopened.read() == [builtin])
        #expect(try reopened.pendingCreativeImports() == [card])
        #expect(try reopened.exportCreativeItem(card.id).json.data == exported.json.data)
        let changed = try CreativeItem.decode(signed(with("body", with("summary", "另一张卡", in: exported.body), in: exported.json)))
        let copy = try reopened.installCreativeItem(changed)
        #expect(copy.id != card.id && copy.summary == "另一张卡")
        let builtinCopy = try reopened.installCreativeItem(from.exportCreativeItem(builtin.id))
        #expect(builtinCopy.id != builtin.id)
        try reopened.write([builtin])
        #expect(try reopened.pendingCreativeImports() == [card, copy, builtinCopy])
        #expect(try reopened.read() == [builtin])
    }

    @Test func assistantRoundTripsOnlyTheDefinitionAndNeverActivatesReceivedAssistants() throws {
        let from = assistants(try scratchDirectory()), toDir = try scratchDirectory()
        let d = AssistantDefinition(id: "shared-assistant", name: "测试助手", kind: .editor, summary: "概括时间线",
                                    instructions: "读工程并概括", tools: ["read_project"])
        _ = try from.confirm(.init(definition: d, origin: .description), by: "user")
        let marker = "PRIVATE_MEMORY_SENTINEL"
        let fileURL = URL(fileURLWithPath: from.path)
        let local = try JSONValue.parse(Data(contentsOf: fileURL))
        let withMemory = with("memory", .object([d.id: ["rules": [.string(marker)], "declined": []]]),
                              in: with("version", 2, in: local))
        try withMemory.data.write(to: fileURL)
        #expect(try from.memory(of: d.id).rules == [marker])
        let exported = try from.exportCreativeItem(d.id)
        #expect(Set(exported.body.objectValue?.keys.map { $0 } ?? []) == ["version", "definition"])
        #expect(exported.body["definition"] == (try JSONValue.parse(JSONEncoder().encode(d))))
        for word in [marker, "memory", "consent", "apiKey", "enabled", "verified"] {
            #expect(!exported.json.text.contains(word))
        }
        #expect(try assistants(toDir).installCreativeItem(CreativeItem.decode(exported.json.data)) == d)
        let reopened = assistants(toDir)
        #expect(try reopened.find(d.id) == nil)
        #expect(try reopened.pendingCreativeImports() == [d])
        #expect(try reopened.memory(of: d.id) == AssistantMemory())
        #expect(try reopened.exportCreativeItem(d.id).json.data == exported.json.data)

        let edited = with("instructions", "另一份说明", in: try #require(exported.body["definition"]))
        let copyItem = try CreativeItem.decode(signed(with("body", with("definition", edited, in: exported.body), in: exported.json)))
        let copy = try reopened.installCreativeItem(copyItem)
        #expect(copy.id != d.id && copy.instructions == "另一份说明")
        #expect(try reopened.pendingCreativeImports() == [d, copy])
        #expect(try reopened.find(copy.id) == nil)
        #expect(try from.find(d.id) == d)
    }

    @Test func assistantCollisionWithActiveDefinitionPreservesMemoryAndUpgradeBackup() throws {
        let directory = try scratchDirectory()
        let library = assistants(directory)
        let d = AssistantDefinition(id: "existing", name: "本地助手", kind: .editor, summary: "",
                                    instructions: "读工程", tools: ["read_project"])
        _ = try library.confirm(.init(definition: d, origin: .description), by: "user")
        let url = URL(fileURLWithPath: library.path)
        let local: JSONValue = try JSONValue.parse(Data(contentsOf: url))
        let v2 = with("memory", ["existing": ["rules": ["只概括时间线"], "declined": []]],
                      in: with("version", 2, in: local))
        try v2.data.write(to: url)
        let item = try library.exportCreativeItem(d.id)
        let copy = try library.installCreativeItem(item)
        #expect(copy.id != d.id)
        #expect(try library.find(d.id) == d)
        #expect(try library.find(copy.id) == nil)
        #expect(try library.memory(of: d.id).rules == ["只概括时间线"])
        #expect(try library.memory(of: copy.id) == AssistantMemory())
        let root = URL(fileURLWithPath: directory).appendingPathComponent("backups")
        let folders = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        let backup = try #require(folders.first { $0.lastPathComponent.hasPrefix("assistants-v2-") })
        #expect(try Data(contentsOf: backup.appendingPathComponent("assistants.json")) == v2.data)
    }

    private func with(_ field: String, _ value: JSONValue?, in json: JSONValue) -> JSONValue {
        var object = json.objectValue ?? [:]
        object[field] = value
        return .object(object)
    }

    private func signed(_ json: JSONValue) -> JSONValue {
        with("contentSHA256", .string(Self.hash(with("contentSHA256", nil, in: json).data)), in: json)
    }

    private func rejects(_ field: String, _ action: () throws -> Void, source: SourceLocation = #_sourceLocation) {
        do {
            try action()
            Issue.record("应拒绝 \(field)", sourceLocation: source)
        } catch {
            #expect(error.localizedDescription.contains(field), "\(error)", sourceLocation: source)
        }
    }

    @Test func envelopeChecksKindVersionFieldsDigestAndUnambiguousJSON() throws {
        let dir = try scratchDirectory()
        let lib = methods(dir)
        let d = try lib.importPackage(methodPackage().data)
        let item = try lib.exportCreativeItem(d.definition.id)
        #expect(item.json == signed(item.json))
        for (key, value): (String, JSONValue) in [
            ("kind", "template"), ("definitionVersion", 2), ("extra", true), ("contentSHA256", "bad"),
            ("id", "changed"),
        ] {
            rejects(key == "id" ? "contentSHA256" : key) { _ = try CreativeItem.decode(with(key, value, in: item.json)) }
        }
        let dup = Data(("{\"id\":\"duplicate\"," + item.json.text.dropFirst()).utf8)
        rejects("id") { _ = try CreativeItem.decode(dup) }
        rejects("id") { _ = try lib.decodeCreativeItem(CreativeItem.decode(signed(with("id", "changed", in: item.json)))) }
    }

    @Test func installersRejectInvalidBodiesBeforeWriting() throws {
        let from = try scratchDirectory(), to = try scratchDirectory()
        let methodLib = methods(from)
        let method = try methodLib.importPackage(methodPackage().data)
        let m = try methodLib.exportCreativeItem(method.definition.id)
        let aLib = assistants(from)
        let def = AssistantDefinition(id: "share", name: "助手", kind: .editor, summary: "",
                                      instructions: "读工程", tools: ["read_project"])
        _ = try aLib.confirm(.init(definition: def, origin: .description), by: "user")
        let a = try aLib.exportCreativeItem(def.id)
        let mDef = try #require(m.body["method"]), aDef = try #require(a.body["definition"])
        for (field, value): (String, JSONValue) in [
            ("tools", ["unregistered"]), ("scopes", ["private"]), ("summary", "参考 /Users/example/private"),
            ("summary", "账号 PRIVATE-ACCOUNT"), ("enabled", true),
        ] {
            rejects(field) {
                let bad = with("method", with(field, value, in: mDef), in: m.body)
                _ = try methods(to).installCreativeItem(CreativeItem.decode(signed(with("body", bad, in: m.json))))
            }
            rejects(field == "tools" ? "unregistered" : field) {
                let bad = with("definition", with(field, value, in: aDef), in: a.body)
                _ = try assistants(to).installCreativeItem(CreativeItem.decode(signed(with("body", bad, in: a.json))))
            }
        }
        rejects("contentSHA256") {
            let bad = with("contentSHA256", "bad", in: m.body)
            _ = try methods(to).installCreativeItem(CreativeItem.decode(signed(with("body", bad, in: m.json))))
        }
        for field in ["memory", "consent", "apiKey", "account", "drafts", "transcripts"] {
            for body in [with(field, "SENTINEL", in: a.body),
                         with("definition", with(field, "SENTINEL", in: aDef), in: a.body)] {
                rejects(field) { _ = try assistants(to).installCreativeItem(CreativeItem.decode(signed(with("body", body, in: a.json)))) }
            }
        }
        let styles = StyleCardLibrary(directory: to, accountName: "private-account")
        let s = try styles.exportCreativeItem("vertical-speech")
        for (field, value): (String, JSONValue) in [("extra", true), ("summary", "参考 file:///etc/secret"),
                                                    ("summary", "账号 private-account"), ("revision", 0)] {
            let bad = with("body", with(field, value, in: s.body), in: s.json)
            rejects(field) { _ = try styles.installCreativeItem(CreativeItem.decode(signed(bad))) }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: to).isEmpty)
    }
}
