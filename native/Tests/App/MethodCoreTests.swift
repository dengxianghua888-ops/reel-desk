// 并发建临时作品库和多次同步落盘，外盘繁忙时这组可能超过 5 秒。
@testable import Agent
import Foundation
import Kernel
import Testing

@MainActor
@Suite struct MethodCoreTests {
    private static let core: JSONValue = [
        "formatVersion": 1, "id": "speech.demo", "name": "口播字幕", "summary": "为口播添加一句字幕",
        "whenToUse": "短口播", "skillMarkdown": "---\nname: speech-demo\ndescription: 口播字幕\n---\n先读工程，再添加字幕。",
        "tools": ["read_project", "add_text", "propose", "read_assets"],
        "scopes": ["project_structure", "media_paths"], "parameters": [], "checklist": ["字幕清楚"],
        "source": ["author": "", "license": "", "origin": "", "version": "1.2"]
    ]

    private static func package(_ method: JSONValue = core, hash: String? = nil) -> JSONValue {
        ["method": method, "contentSHA256": .string(hash ?? MethodHash.sha256(method["skillMarkdown"]?.stringValue ?? ""))]
    }

    private static func modified(_ key: String, _ value: JSONValue, in base: JSONValue = core) -> JSONValue {
        var o = base.objectValue!
        o[key] = value
        return .object(o)
    }

    private func rejected(_ field: String, _ action: () throws -> Void, sourceLocation: SourceLocation = #_sourceLocation) {
        do {
            try action()
            Issue.record("应该拒绝 \(field)", sourceLocation: sourceLocation)
        } catch {
            #expect(error.localizedDescription.contains(field), "\(error)", sourceLocation: sourceLocation)
        }
    }

    @Test func methodPackagesRejectInvalidFieldsAndLeaveNoFile() throws {
        let rig = try Rig()
        defer { rig.clean() }
        let lib = MethodHash.library(directory: rig.dir.path)
        func reject(_ field: String, _ data: Data) {
            rejected(field, { _ = try lib.importPackage(data) })
        }
        reject("size", Data(repeating: 65, count: 256 * 1024 + 1))
        reject("UTF-8", Data([0xff]))
        reject("UTF-8", try #require(#"{"method":{},"contentSHA256":""}"#.data(using: .utf16LittleEndian)))
        reject("JSON", Data("{\"method\":{},}".utf8))
        reject("JSON", Data("{".utf8))
        let valid = Self.package().text
        reject("contentSHA256", Data(("{\"contentSHA256\":\"dup\"," + valid.dropFirst()).utf8))
        reject("unexpected", Self.modified("unexpected", true, in: Self.package()).data)
        reject("command", Self.package(Self.modified("command", "run")).data)
        let source = Self.modified("bookmark", "opaque", in: Self.core["source"]!)
        reject("source.bookmark", Self.package(Self.modified("source", source)).data)
        let bookmark = Data(("book" + String(repeating: "0", count: 40)).utf8).base64EncodedString()
        reject("source.origin", Self.package(Self.modified("source",
            Self.modified("origin", .string(bookmark), in: Self.core["source"]!))).data)
        let parameters: JSONValue = [["name": "长度", "description": "秒", "shell": "run"]]
        reject("parameters", Self.package(Self.modified("parameters", parameters)).data)
        for (field, value): (String, JSONValue) in [
            ("formatVersion", 2), ("formatVersion", false), ("tools", ["run_shell"]), ("tools", [true]),
            ("scopes", ["private"]), ("name", " "), ("name", .string(String(repeating: "名", count: 81))),
            ("skillMarkdown", "\n"), ("skillMarkdown", .string(String(repeating: "字", count: 32_769))),
            ("skillMarkdown", "参考 /Users/other/local"), ("summary", "参考 /Volumes/Private"),
            ("whenToUse", "参考 ~/clips"), ("checklist", ["打开 FILE://host/local"]),
            ("parameters", [["name": "素材", "description": "/private/secret"]])
        ] {
            reject(field, Self.package(Self.modified(field, value)).data)
        }
        reject("contentSHA256", Self.package(hash: String(repeating: "0", count: 64)).data)
        #expect(!FileManager.default.fileExists(atPath: lib.path))
    }

    @Test func methodLibraryImportsSkillAndCopiesDuplicateIDs() throws {
        let rig = try Rig()
        defer { rig.clean() }
        let builtin = try JSONDecoder().decode(MethodDefinition.self, from: Self.core.data)
        let lib = MethodHash.library(directory: rig.dir.path, builtins: [builtin])
        #expect(try lib.all().first?.enabled == true)
        let markdown = "---\r\nname: 口播检查\r\ndescription: 检查字幕\r\n---\r\n先读工程。"
        let raw = try lib.importSkill(Data(markdown.utf8))
        #expect(raw.definition.skillMarkdown == markdown)
        #expect(raw.definition.name == "口播检查")
        #expect(raw.definition.scopes == [.projectStructure])
        #expect(Set(raw.definition.tools).isSubset(of: AssistantDefinition.readTools))
        #expect(!raw.verified && !raw.enabled)
        rejected("skillMarkdown") { _ = try lib.importSkill(Data("---\nname: only\n---\n".utf8)) }
        let copy = try lib.importPackage(Self.package().data)
        #expect(copy.definition.id != builtin.id)
        #expect(copy.definition.name == builtin.name + "（副本）")
        #expect(!copy.enabled && !copy.verified)
        let noBuiltins = MethodHash.library(directory: rig.dir.path)
        let original = try noBuiltins.importPackage(Self.package().data)
        try noBuiltins.setEnabled(original.definition.id, true)
        let secondCopy = try noBuiltins.importPackage(Self.package(Self.modified("summary", "副本的新简介")).data)
        #expect(original.definition.id == builtin.id)
        #expect(secondCopy.definition.id != original.definition.id)
        let stillOriginal = try #require(noBuiltins.all().first { $0.definition.id == original.definition.id })
        #expect(stillOriginal.enabled && stillOriginal.definition == original.definition)
        #expect(try noBuiltins.all().contains(secondCopy))
    }

    @Test func methodExportRejectsLocalAccount() throws {
        let rig = try Rig()
        defer { rig.clean() }
        let lib = MethodHash.library(directory: rig.dir.path)
        let user = try lib.importPackage(Self.package(Self.modified("summary", .string(NSUserName()))).data)
        rejected("summary") { _ = try lib.exportPackage(user.definition.id) }
        let other = MethodLibrary(directory: rig.dir.path, accountName: "unrelated", sha256: MethodHash.sha256)
        #expect(try !other.exportPackage(user.definition.id).isEmpty)
        let short = MethodLibrary(directory: rig.dir.path, accountName: "li", sha256: MethodHash.sha256)
        let portable = try short.importPackage(Self.package(Self.modified("summary", "Split the clip")).data)
        #expect(try !short.exportPackage(portable.definition.id).isEmpty)
        let named = try short.importPackage(Self.package(Self.modified("summary", "本地账号 LI。")).data)
        rejected("summary") { _ = try short.exportPackage(named.definition.id) }
        let single = MethodLibrary(directory: rig.dir.path, accountName: "a", sha256: MethodHash.sha256)
        let raw = try single.importSkill(Data("Read project.".utf8))
        #expect(try !single.exportPackage(raw.definition.id).isEmpty)
    }

    @Test func methodLibraryWritesAtomicallyAndPreservesInvalidFiles() throws {
        let rig = try Rig()
        defer { rig.clean() }
        let lib = MethodHash.library(directory: rig.dir.path)
        let saved = try lib.importPackage(Self.package().data)
        let url = URL(fileURLWithPath: lib.path)
        let previous = try FileHandle(forReadingFrom: url)
        defer { try? previous.close() }
        let old = try Data(contentsOf: url)
        try lib.setEnabled(saved.definition.id, true)
        #expect(try previous.readToEnd() == old)
        #expect(try lib.all().first?.enabled == true)
        #expect(try FileManager.default.contentsOfDirectory(atPath: rig.dir.path) == ["methods.json"])
        let badRecord = String(decoding: old, as: UTF8.self).replacingOccurrences(of: "add_text", with: "run_shell")
        for bad in ["{", #"{"format":"editing-agent/methods","version":2,"methods":[]}"#, badRecord] {
            try Data(bad.utf8).write(to: url)
            #expect(throws: (any Error).self) { try lib.setEnabled(saved.definition.id, false) }
            #expect(try Data(contentsOf: url) == Data(bad.utf8))
        }
    }

    @Test func methodPackageMovesBetweenLibrariesAndRunsWithBothPermissionLimits() async throws {
        let a = try Rig(), b = try Rig()
        defer { a.clean(); b.clean() }
        let libraryA = MethodHash.library(directory: a.dir.path)
        let methodA = try libraryA.importPackage(Self.package().data)
        let out = a.dir.appendingPathComponent("method.json"), moved = b.dir.appendingPathComponent("incoming.json")
        try libraryA.exportPackage(methodA.definition.id).write(to: out)
        try FileManager.default.moveItem(at: out, to: moved)
        try FileManager.default.removeItem(at: a.dir)
        let data = try Data(contentsOf: moved)
        for privateText in ["/Users/", "/Volumes/", a.dir.path, NSUserName(), "bookmark"] {
            #expect(data.range(of: Data(privateText.utf8)) == nil)
        }
        let libraryB = MethodHash.library(directory: b.dir.path)
        let imported = try libraryB.importPackage(data)
        let id = imported.definition.id
        let model = ScriptedModel([
            reply("旧会话"),
            .init(content: [
                ContentBlock.toolUse(id: "read", name: "read_project", input: [:]),
                ContentBlock.toolUse(id: "blocked", name: "read_assets", input: [:]),
                addText(id: "subtitle", text: "你好，这是口播字幕"),
                ContentBlock.toolUse(id: "propose", name: "propose", input: ["title": "添加口播字幕"])
            ], stopReason: "tool_use"),
            reply("已提交口播字幕")
        ])
        let asked = MethodConsentLog()
        var config = AssistantConfig()
        config.tools = ["add_text", "read_project", "propose", "read_journal"]
        config.scopes = [.projectStructure, .transcripts]
        config.granted = [.transcripts, .mediaPaths]
        let service = AssistantService(preferences: b.preferences, keys: MemoryKeyStore(), ask: { scopes in
            await asked.add(scopes)
            return Dictionary(uniqueKeysWithValues: scopes.map { ($0, .session) })
        }, model: model, config: config)
        let work = try b.work("spoken")
        service.attach(work)
        let session = try #require(service.session)
        _ = try await session.send("旧需求")
        do {
            try await session.startMethod(id, in: libraryB)
            Issue.record("应该拒绝 enabled")
        } catch {
            #expect(error.localizedDescription.contains("enabled"))
        }
        #expect(await session.history.count == 2)
        try libraryB.setEnabled(id, true)
        let restricted = try libraryB.configuration(for: id, base: config)
        #expect(restricted.scopes == [.projectStructure] && restricted.granted.isEmpty)
        try await session.startMethod(id, in: libraryB)
        #expect(await session.history.isEmpty)
        let answer = try await session.send("给这段口播加字幕")
        let requests = await model.requests
        #expect(requests[1].system.contains(imported.definition.skillMarkdown))
        #expect(requests[1].messages.count == 1)
        #expect(Set(requests[1].tools.map(\.name)) == ["add_text", "propose", "read_project"])
        #expect(answer.toolCalls.map(\.isError) == [false, true, false, false])
        #expect(await asked.scopes == [.projectStructure])
        let drafts = await work.engine.liveDrafts()
        #expect(drafts.count == 1)
        #expect(drafts.first?.actor == "agent:assistant")
        #expect(drafts.first?.title == "添加口播字幕〔方法 speech.demo@1.2〕")
        #expect(await work.engine.currentState().seq == 0)
        try libraryB.setEnabled(id, false)
        await #expect(throws: MethodError.self) { _ = try await session.send("继续") }
        #expect(await model.requests.count == 3)
        await b.close()
    }

    @Test func savingAsMethodSharesOnlyUserTextAndToolNamesAndWaitsForConfirmation() async throws {
        let rig = try Rig()
        defer { rig.clean() }
        let lib = MethodHash.library(directory: rig.dir.path)
        let tool = ContentBlock.toolUse(id: "make", name: "submit_method", input: Self.core)
        let model = ScriptedModel([
            .init(content: [addText(id: "secret-tool-argument", text: "SECRET_FROM_TOOL_RESULT")], stopReason: "tool_use"),
            reply("SECRET_MODEL_TEXT"),
            .init(content: [ContentBlock.toolUse(id: "bad", name: "submit_method", input: Self.modified("tools", ["fake"])),
                            tool], stopReason: "tool_use"), reply("已交"),
            .init(content: [tool], stopReason: "tool_use"), reply("已交")
        ])
        let service = rig.service(model: model, ask: { _ in [.projectStructure: .session] })
        service.attach(try rig.work("source"))
        let session = try #require(service.session)
        _ = try await session.send("为口播加字幕")
        let cancelled = try await session.saveAsMethod(in: lib) { proposed in
            #expect(proposed.name == "口播字幕")
            #expect((try? lib.all()) == [])
            return false
        }
        #expect(cancelled == nil)
        #expect(try lib.all().isEmpty)
        let requests = await model.requests
        let prompt = requests[2].messages.flatMap(\.content).map(\.text).joined()
        #expect(requests[1].messages.flatMap(\.content).map(\.text).joined().contains("SECRET_FROM_TOOL_RESULT"))
        #expect(prompt.contains("为口播加字幕") && prompt.contains("add_text"))
        for secret in ["SECRET_FROM_TOOL_RESULT", "SECRET_MODEL_TEXT", "secret-tool-argument", "project_structure"] {
            #expect(!prompt.contains(secret))
        }
        #expect(requests[2].tools.map(\.name) == ["submit_method"])
        #expect(requests[3].messages.flatMap(\.content).contains { $0["is_error"] == true && $0.text.contains("tools") })
        let saved = try await session.saveAsMethod(in: lib) { _ in true }
        #expect(saved != nil)
        #expect(try lib.all().count == 1)
        await rig.close()
    }
}

private actor MethodConsentLog {
    private(set) var scopes: Set<DataScope> = []
    func add(_ value: Set<DataScope>) { scopes.formUnion(value) }
}
