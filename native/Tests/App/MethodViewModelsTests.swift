import Agent
import Foundation
import Testing

@MainActor
@Suite struct MethodViewModelsTests {
    private static let definition: JSONValue = [
        "formatVersion": 1, "id": "speech.demo", "name": "口播字幕", "summary": "加一句字幕",
        "whenToUse": "短口播", "skillMarkdown": "先了解工程，再加字幕。",
        "tools": ["read_project", "add_text", "propose"], "scopes": ["project_structure"],
        "parameters": [["name": "字幕", "description": "要加的文字"]], "checklist": ["文字清楚"],
        "source": ["author": "测试作者", "license": "CC0", "origin": "测试包", "version": "1.2"]
    ]

    private func package(in rig: Rig, valid: Bool = true) throws -> URL {
        let url = rig.dir.appendingPathComponent(valid ? "method.json" : "invalid.json")
        let hash = valid ? MethodHash.sha256(Self.definition["skillMarkdown"]!.stringValue!) : "invalid"
        let package: JSONValue = ["method": Self.definition, "contentSHA256": .string(hash)]
        try package.data.write(to: url)
        return url
    }

    @Test func importShowsValidationAndDuplicateAndExportCanBeImported() async throws {
        let a = try Rig(), b = try Rig()
        defer { a.clean(); b.clean() }
        let library = MethodLibraryModel(MethodHash.library(directory: a.dir.path))
        let pkg = try package(in: a)
        await library.importFile(pkg)
        let original = try #require(library.records.first)
        #expect(library.status == "已导入")
        #expect(original.definition.id == "speech.demo" && !original.enabled && !original.verified)
        await library.importFile(try package(in: a, valid: false))
        #expect(library.status == "contentSHA256：与 SKILL.md 全文的 SHA-256 不符")
        #expect(library.records == [original])
        await library.importFile(pkg)
        #expect(library.status == "已作为副本导入")
        #expect(library.records.count == 2)
        #expect(library.records.last?.definition.id != original.definition.id)
        let out = b.dir.appendingPathComponent("export.json")
        await library.exportFile(original.definition.id, to: out)
        let exported = try Data(contentsOf: out)
        await library.exportFile(try #require(library.records.last?.definition.id), to: out)
        #expect(try Data(contentsOf: out) == exported)
        let reopened = MethodLibraryModel(MethodHash.library(directory: b.dir.path))
        await reopened.importFile(out)
        #expect(reopened.records.first?.definition == original.definition)
        let skill = b.dir.appendingPathComponent("SKILL.md")
        let markdown = "---\nname: 字幕检查\ndescription: 检查字幕\n---\n先读工程。"
        try Data(markdown.utf8).write(to: skill)
        await reopened.importFile(skill)
        #expect(reopened.records.last?.definition.skillMarkdown == markdown)
    }

    @Test func externalMethodsNeedReviewAndConfirmationBeforeEnabling() async throws {
        let rig = try Rig()
        defer { rig.clean() }
        let library = MethodLibraryModel(MethodHash.library(directory: rig.dir.path))
        await library.importFile(try package(in: rig))
        let id = try #require(library.records.first?.definition.id)
        #expect(!library.canToggle(id))
        await library.setEnabled(id, true) {
            Issue.record("没打开正文就请求确认")
            return true
        }
        #expect(library.records.first?.enabled == false)
        let definition = try #require(library.openBody(id))
        #expect(definition.skillMarkdown == "先了解工程，再加字幕。")
        #expect(library.canToggle(id))
        await library.setEnabled(id, true) { false }
        #expect(library.records.first?.enabled == false)
        await library.setEnabled(id, true) { true }
        #expect(library.records.first?.enabled == true && library.records.first?.verified == false)
    }

    @Test func paneOnlyOffersEnabledMethodsAndUseStartsFreshWithParameters() async throws {
        let rig = try Rig()
        defer { rig.clean() }
        let library = MethodLibraryModel(MethodHash.library(directory: rig.dir.path))
        await library.importFile(try package(in: rig))
        let id = try #require(library.records.first?.definition.id)
        let model = ScriptedModel([
            reply("旧会话"),
            .init(content: [
                ContentBlock.toolUse(id: "read", name: "read_project", input: [:]),
                addText(id: "subtitle", text: "你好，这是口播字幕"),
                ContentBlock.toolUse(id: "propose", name: "propose", input: ["title": "添加口播字幕"])
            ], stopReason: "tool_use"),
            reply("已提交")
        ])
        let service = rig.service(model: model, ask: { _ in [.projectStructure: .always] })
        let pane = AssistantPaneModel(service)
        let work = try rig.work("spoken")
        service.attach(work)
        #expect(library.enabledMethods.isEmpty)
        _ = library.openBody(id)
        await library.setEnabled(id, true) { true }
        #expect(library.enabledMethods.map(\.id) == [id])
        pane.prompt = "旧需求"
        try await #require(pane.send()).value
        await pane.useMethod(id, values: [""], in: library)
        #expect(pane.activeMethod == nil)
        await pane.useMethod(id, values: ["你好，这是口播字幕"], in: library)
        #expect(pane.rows.isEmpty && pane.activeMethod?.id == id)
        #expect(pane.prompt.contains("字幕：你好，这是口播字幕"))
        try await #require(pane.send()).value
        let requests = await model.requests
        #expect(requests[1].messages.count == 1)
        #expect(requests[1].system.contains("先了解工程，再加字幕。"))
        #expect(await work.engine.liveDrafts().first?.title == "添加口播字幕〔方法 speech.demo@1.2〕")
        #expect(rig.preferences.alwaysAllowed == [.projectStructure])
        service.clearAlways(.projectStructure)
        #expect(rig.preferences.alwaysAllowed.isEmpty)
        #expect(pane.rows.isEmpty && pane.activeMethod?.id == id)
        await library.setEnabled(id, false) { true }
        #expect(library.enabledMethods.isEmpty)
        await rig.close()
    }

    @Test func saveAsMethodWaitsForTheUserAndPublishesTheSavedRecord() async throws {
        let rig = try Rig()
        defer { rig.clean() }
        let storage = MethodHash.library(directory: rig.dir.path)
        let library = MethodLibraryModel(storage)
        let draft = ModelResponse(content: [
            ContentBlock.toolUse(id: "make", name: "submit_method", input: Self.definition)
        ], stopReason: "tool_use")
        let service = rig.service(model: ScriptedModel([reply("可以加字幕"), draft, reply("已交"), draft, reply("已交")]))
        let pane = AssistantPaneModel(service)
        service.attach(try rig.work("spoken"))
        pane.prompt = "给口播加字幕"
        try await #require(pane.send()).value
        try await #require(pane.saveMethod(in: library) { proposed in
            #expect(proposed.name == "口播字幕" && proposed.skillMarkdown == "先了解工程，再加字幕。")
            #expect(proposed.tools == ["read_project", "add_text", "propose"])
            #expect(proposed.scopes == [.projectStructure])
            #expect((try? storage.all()) == [])
            return false
        }).value
        #expect(try storage.all().isEmpty)
        try await #require(pane.saveMethod(in: library) { _ in
            #expect((try? storage.all()) == [])
            return true
        }).value
        #expect(try storage.all() == library.records && library.records.count == 1)
        #expect(library.records.first?.enabled == false)
        await rig.close()
    }
}
