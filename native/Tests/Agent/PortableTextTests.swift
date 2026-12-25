import Agent
import Foundation
import Kernel
import Testing

@Suite struct PortableTextTests {
    @Test(arguments: [
        // 孤立的 % 不能关掉解码
        "50% 完成，见 %2FUsers%2Fme/a", "100%的把握：%2fopt%2fx", "%zz %+1 之后 %24HOME",
        // 更多的起点
        "缓存：/opt/x", "cache:/opt/x", "素材,/opt/x", "素材，/opt/x", "先剪;/opt/x", "先剪；/opt/x",
        "见下。/opt/x", "see below./opt/x", "甲、/opt/x",
        // 保留目录在哪里出现都算
        "cache:/private/var/x", "前缀x/private/tmp/a", "分镜在x/var/folders/ab",
        "https://example.com/a?src=/Users/me", "https://example.com/a?src=%2Fprivate%2Ftmp",
        // 网址的参数和片段照普通文字查
        "https://example.invalid/diagnostic?localFile=/bin/sh", "https://example.invalid/d?a=1&f=/bin/sh&b=2",
        "https://example.invalid/d#file=/bin/sh", "https://example.invalid/d?f=\"/bin/sh\"",
        "https://example.invalid/d?f='/bin/sh'", "HTTPS://EXAMPLE.invalid/d?f=/bin/sh",
        "https://example.invalid/d?src=cache:/opt/x", "https://example.invalid/d#a,/opt/x",
        "https://example.com/a?next=%2Fopt%2Fx", "https://example.invalid/x=/bin/sh",
        "https://example.invalid/x%20/bin/sh", "https://example.invalid/d。/opt/x",
        // 逐个解码不能让原文里认得出的内容消失
        "100% =/%20x",
        // HOME 和钥匙串
        "打开 $HOME/clips", "$HOME目录", "根是 ${HOME}", "keychain:editing-agent", "Keychain:x",
        "钥匙串：剪辑", "钥匙串:剪辑",
        // 网址挖掉之后，旁边的路径照拦
        "https://example.com/a，/opt/x", "[甲](https://example.com/a)[乙](/opt/x)", "file:///etc/x",
    ])
    func rejected(_ text: String) {
        #expect(throws: MethodError.self) { try PortableText().validate(.string(text)) }
    }

    @Test(arguments: [
        "https://example.com/a/b?x=1#y", "[说明](https://example.com/a/b) 和 <http://example.com/c>",
        "见:https://example.com/a,https://example.com/b;https://example.com/c",
        "https://example.com/%E3%80%82/b", "https://example.com/a?q=剪辑&page=2", "https://example.com/a#/route",
        "https://example.com/private/help", "关键字：/转场", "片尾显示：/完/", "推近。/拉远。",
        "查看 https://example.com/教程，/剪辑",
        "参考 https://example.com/教程/分镜。", "12:30", "16:9", "1/2", "and/or", "成片/花絮",
        "见 ./ref.md 和 ../a/b", "放在。./x", "50% 完成", "$HOMEPAGE", "钥匙串访问",
    ])
    func accepted(_ text: String) throws {
        try PortableText().validate(.string(text))
    }

    @Test func storedMethodWithPathStaysReadableButCannotBeUsedOrExported() throws {
        let library = MethodLibrary(directory: try scratchDirectory(), registered: ["read_project"],
                                    accountName: "private-account", sha256: { $0 })
        let definition = MethodDefinition(id: "old", name: "旧方法", summary: "", whenToUse: "",
                                          skillMarkdown: "缓存放在 缓存：/opt/x", tools: ["read_project"],
                                          scopes: [], source: .init(version: "1"))
        let json = try JSONValue.parse(JSONEncoder().encode(definition))
        let file = URL(fileURLWithPath: library.path)
        for enabled in [false, true] {
            let bytes = JSONValue.object([
                "format": "editing-agent/methods", "version": 1, "disabledBuiltins": [],
                "methods": [["definition": json, "enabled": .bool(enabled), "verified": false]],
            ]).data
            try bytes.write(to: file)
            #expect(try library.all().map(\.definition) == [definition])
            #expect(throws: MethodError.self) { try library.setEnabled("old", true) }
            #expect(throws: MethodError.self) { try library.configuration(for: "old", base: AssistantConfig()) }
            #expect(throws: MethodError.self) { try library.exportPackage("old") }
            #expect(throws: MethodError.self) { try library.exportCreativeItem("old") }
            #expect(try Data(contentsOf: file) == bytes)
        }
    }

    @Test func oldMethodNamingTheAccountListsButCannotBeEnabledOrUsed() throws {
        let library = MethodLibrary(directory: try scratchDirectory(), registered: ["read_project"],
                                    accountName: "private-account", sha256: { $0 })
        let definition = MethodDefinition(id: "old", name: "旧方法", summary: "", whenToUse: "", skillMarkdown: "交给 private-account 复核",
                                          tools: ["read_project"], scopes: [], source: .init(version: "1"))
        let bytes = JSONValue.object(["format": "editing-agent/methods", "version": 1, "disabledBuiltins": [],
            "methods": [["definition": try JSONValue.parse(JSONEncoder().encode(definition)),
                         "enabled": true, "verified": false]]]).data
        try bytes.write(to: URL(fileURLWithPath: library.path))
        #expect(try library.all().map(\.definition) == [definition])
        #expect(throws: MethodError.self) { try library.setEnabled("old", true) }
        #expect(throws: MethodError.self) { try library.requireEnabled("old") }
        #expect(throws: MethodError.self) { try library.configuration(for: "old", base: AssistantConfig()) }
        #expect(try Data(contentsOf: URL(fileURLWithPath: library.path)) == bytes)
        let forged = Data(String(decoding: bytes, as: UTF8.self).replacing("\"verified\":false", with: "\"verified\":true").utf8)
        try forged.write(to: URL(fileURLWithPath: library.path))
        #expect(throws: MethodError.self) { try library.setEnabled("old", false) }  // 手改成已验证：读库就拒绝
        #expect(try forged != bytes && Data(contentsOf: URL(fileURLWithPath: library.path)) == forged)
    }

    @Test func accountNameInBuiltinDoesNotBlockItButStillBlocksCustomMethod() throws {
        func method(_ id: String) -> MethodDefinition {
            MethodDefinition(id: id, name: id, summary: "", whenToUse: "", skillMarkdown: "交给 agent 复核",
                             tools: ["read_project"], scopes: [], source: .init(version: "1"))
        }
        let library = MethodLibrary(directory: try scratchDirectory(), builtins: [method("builtin")],
                                    registered: ["read_project"], accountName: "agent", sha256: { $0 })
        try JSONValue.object(["format": "editing-agent/methods", "version": 1, "disabledBuiltins": [],
            "methods": [["definition": try JSONValue.parse(JSONEncoder().encode(method("custom"))),
                         "enabled": true, "verified": false]]]).data.write(to: URL(fileURLWithPath: library.path))
        try library.setEnabled("builtin", true)
        #expect(try library.requireEnabled("builtin") == method("builtin"))
        #expect(try library.configuration(for: "builtin", base: AssistantConfig()).system.contains("交给 agent 复核"))
        #expect(throws: MethodError.self) { try library.setEnabled("custom", true) }
        #expect(throws: MethodError.self) { try library.configuration(for: "custom", base: AssistantConfig()) }
    }
}
