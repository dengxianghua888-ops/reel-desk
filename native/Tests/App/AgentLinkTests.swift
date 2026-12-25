// 外接 Agent 在应用里的落脚：没打开作品时回清楚的错误、不崩；打开了就转给那个作品，命令和导入进 Agent
// 自己的草稿，提交后（开着自动采用）才并进工程；换作品只换目标。import_media 的计划是 ImportAsset 加
// InsertClip，同一个文件只登记一次。经 AgentTools 调，和 MCP 服务里走的是同一条路。媒体探测用替身。
import Agent
import Foundation
import Kernel
import Testing

@Suite struct AgentLinkTests {
    private let gate = FileGate(label: "素材", callbackQueue: DispatchQueue(label: "测试回调"))
    private let actor = "agent:测试 1.0"

    private func tools(_ ep: WorkEndpoint) -> AgentTools {
        let importer = WorkImporter(endpoint: ep, gate: gate, probe: { _ in eightSeconds })
        return AgentTools(endpoint: ep, media: MediaHooks(importer: importer))
    }

    private func work(_ lib: Library, _ name: String) throws -> WorkEndpoint.Target {
        let item = try lib.create(name: name)
        return .init(id: item.id, name: name, engine: try lib.open(item.id))
    }

    private func text(_ r: ToolResult?) -> String { r?.content.first?["text"]?.stringValue ?? "" }

    @Test func withoutAWorkCommandsSayWhatToDoAndNothingCrashes() async throws {
        let t = tools(WorkEndpoint())
        #expect(t.list().contains { $0["name"]?.stringValue == "split_clip" })
        #expect(t.list().contains { $0["name"]?.stringValue == "propose" })
        let calls: [(String, [String: JSONValue])] = [
            ("split_clip", ["clip": "a", "at": 1, "newID": "b"]), ("import_media", ["path": "/不存在.mov"]),
            ("undo", [:]), ("propose", ["title": "试试"])]
        for (name, args) in calls {
            let r = await t.call(name, arguments: args, actor: actor)
            #expect(r?.isError == true && text(r).contains("先在剪辑 Agent 里打开一个作品"), "\(name)：\(text(r))")
        }
        let read = await t.call("read_project", arguments: [:], actor: actor)
        #expect(read?.isError == false && read?.structured?["seq"]?.intValue == 0)
    }

    @Test func importGoesToTheDraftAndAutoAdoptionBringsItIn() async throws {
        let lib = try Library.open(try scratchDir().appendingPathComponent("库").path)
        let ep = WorkEndpoint()
        let w = try work(lib, "第 12 期")
        _ = try await w.engine.setAutoAdopt(true, actor: "user")
        ep.attach(w)
        var changes = w.engine.changes().makeAsyncIterator() // 界面刷新跟的就是这条流
        let file = try sample("口播.mov", bytes: 4000)
        let t = tools(ep)
        let args: [String: JSONValue] = ["path": .string(file.path), "request_key": "口播导入"]
        let first = await t.call("import_media", arguments: args, actor: actor)
        let replay = await t.call("import_media", arguments: args, actor: actor)
        var replayed = replay?.structured?.objectValue
        #expect(replayed?.removeValue(forKey: "duplicate") == true && replayed == first?.structured?.objectValue)
        let second = await t.call("import_media", arguments: ["path": .string(file.path)], actor: actor)
        #expect(first?.isError == false && second?.isError == false, "\(text(first)) \(text(second))")
        #expect(await w.engine.document().assets.isEmpty, "提交前工程不变")

        let proposed = await t.call("propose", arguments: ["title": "放两段口播"], actor: actor)
        #expect(proposed?.structured?["status"]?.stringValue == "adopted", "\(text(proposed))")
        let doc = await w.engine.document()
        #expect(doc.assets.count == 1)
        let clips = try #require(doc.track("v1")).clips
        #expect(clips.map(\.start) == [0, eightSeconds.duration])
        #expect(clips.allSatisfy { $0.sourceOut == eightSeconds.duration })
        let adopt = try #require(try await w.engine.entries(after: 0, limit: 10).last)
        #expect(adopt.name == "adopt_draft" && adopt.actor == "auto:" + actor)
        let params = try JSONValue.parse(adopt.params)
        #expect(params["author"]?.stringValue == actor)
        #expect(params["steps"]?.arrayValue?.compactMap { $0["name"]?.stringValue }
            == ["import_asset", "insert_clip", "insert_clip"])
        // 草稿里的两次导入不进主线；并进来的这一次是订阅之后主线唯一的一次提交
        let change = try #require(await changes.next())
        #expect(change.first == change.seq && change.seq == adopt.seq)
        #expect(change.command == "adopt_draft" && change.actor == "auto:" + actor)
        await w.engine.close()
        lib.close()
    }

    @Test func switchingWorksOnlyMovesTheTarget() async throws {
        let lib = try Library.open(try scratchDir().appendingPathComponent("库").path)
        let ep = WorkEndpoint()
        let a = try work(lib, "甲"), b = try work(lib, "乙")
        let file = try sample("片头.mov", bytes: 2000)
        let t = tools(ep)
        ep.attach(a)
        _ = await t.call("import_media", arguments: ["path": .string(file.path)], actor: actor)
        ep.attach(b)
        _ = await t.call("import_media", arguments: ["path": .string(file.path)], actor: actor)
        for w in [a, b] {
            let id = try #require(await w.engine.openDraft(of: actor))
            #expect(try await w.engine.draft(id)?.steps.map(\.name) == ["import_asset", "insert_clip"])
            #expect(await w.engine.lastSeq == 0, "没提交，工程和日志都不动")
        }
        // 回首页后：命令回错误；读的工具给空，读不到刚才那个作品
        ep.attach(nil)
        let split = await t.call("split_clip", arguments: ["clip": "x", "at": 1, "newID": "y"], actor: actor)
        #expect(split?.isError == true)
        let drafts = await t.call("read_draft", arguments: [:], actor: actor)
        #expect(drafts?.isError == false && drafts?.structured?["drafts"]?.arrayValue?.isEmpty == true)
        await a.engine.close()
        await b.engine.close()
        lib.close()
    }
}
