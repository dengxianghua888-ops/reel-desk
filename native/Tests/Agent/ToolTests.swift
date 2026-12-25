// 工具：清单和命令清单一致；命令进草稿、回执在落盘之后；错误参数不改草稿和工程；读取（读工程默认读草稿）、
// 撤销重做只管自己的草稿、媒体三类。提交建议和草稿的工具见 DraftToolTests。
import Agent
import Foundation
import Kernel
import Testing

@Suite struct ToolTests {
    let builtins = ["read_project", "read_assets", "read_changes", "read_journal", "undo", "redo", "propose", "read_draft",
                    "rebase_draft", "discard_draft", "await_review", "read_frame", "import_media", "export_video", "transcribe",
                    "read_transcript", "delete_words"]

    @Test func toolListMatchesCommandList() async throws {
        let rig = try await Rig(start: false)
        let tools = rig.tools.list()
        let names = tools.compactMap { $0["name"]?.stringValue }
        // 内核登记表里的每条命令都成了工具，顺序、名字、说明、参数结构都取自命令清单。
        let infos = rig.endpoint.registry.infos
        #expect(infos.map(\.name) == CommandRegistry.standard.names && !infos.isEmpty)
        #expect(names == infos.map(\.name) + builtins)
        #expect(Set(names).count == names.count)
        for info in infos {
            let tool = try #require(tools.first { $0["name"]?.stringValue == info.name })
            var schema = try #require(tool["inputSchema"]?.objectValue)
            var properties = try #require(schema["properties"]?.objectValue)
            properties.removeValue(forKey: "request_key")
            schema["properties"] = .object(properties)
            #expect(JSONValue.object(schema) == (try JSONValue.parse(info.paramsSchema)))
            #expect(tool["inputSchema"]?["type"] == "object")
            #expect(tool["description"]?.stringValue?.hasPrefix(info.summary) == true)
            #expect(tool["annotations"]?["readOnlyHint"] == false)
            #expect(tool["annotations"]?["destructiveHint"] == .bool(!info.undoable))
        }
        let keyed = Set(infos.map(\.name) + ["propose", "undo", "redo", "discard_draft", "import_media", "delete_words"])
        for tool in tools {
            #expect(tool["inputSchema"]?["type"] == "object")
            #expect(tool["description"]?.stringValue?.isEmpty == false)
            let name = try #require(tool["name"]?.stringValue)
            let key = tool["inputSchema"]?["properties"]?["request_key"]
            #expect(keyed.contains(name) ? key?["type"] == "string" : key == nil, "\(name)")
            #expect(tool["inputSchema"]?["required"]?.arrayValue?.contains("request_key") != true, "\(name)")
        }
        let readOnly = tools.filter { $0["annotations"]?["readOnlyHint"] == true }.compactMap { $0["name"]?.stringValue }
        #expect(readOnly == ["read_project", "read_assets", "read_changes", "read_journal", "read_draft", "await_review", "read_frame",
                             "read_transcript"])
        #expect(AssistantDefinition.readTools == Set(readOnly))  // 评审能用的读取工具就是这些
    }

    @Test func commandGoesIntoTheDraftAndIsStoredBeforeTheReply() async throws {
        let rig = try await Rig()
        let client = try rig.connect()
        defer { client.close() }
        for i in 1...5 {
            let s = try structured(try await client.call(call(Int64(i), "insert_clip", insertArgs("c\(i)", start: Int64(i) * second))))
            let draft = try #require(s["draft"]?.intValue)
            #expect(s["steps"] == .int(Int64(i)) && s["baseline"] == 1)
            // 回复一到就另开一个连接查库：这一步已经提交了。
            #expect(try rawInt(rig.dbPath, "SELECT count(*) FROM draft_step WHERE draft = \(draft) AND n = \(i)") == 1)
            #expect(s["diff"]?["a"]?.arrayValue?.first?["c"]?["id"] == .string("c\(i)"))
        }
        #expect(try rig.journalCount() == 1)  // 工程不动（只有登记 a1 那一步）
    }

    @Test func badArgumentsLeaveProjectUntouched() async throws {
        let rig = try await Rig()
        let client = try rig.connect()
        defer { client.close() }
        _ = try structured(try await client.call(call(1, "insert_clip", insertArgs("c1", length: 4 * second))))
        let id = try #require(await rig.endpoint.openDraft(of: "agent:probe 1.0"))
        let before = try await rig.endpoint.draft(id)?.document
        let bad: [(String, [String: JSONValue])] = [
            ("split_clip", ["clip": "nope", "at": .int(second), "newID": "c9"]),  // 片段不存在
            ("split_clip", ["clip": "c1", "at": .int(9 * second), "newID": "c9"]),  // 切点在片段外
            ("split_clip", ["clip": "c1", "at": "一秒", "newID": "c9"]),  // 类型不对
            ("insert_clip", ["track": "v1"]),  // 缺字段
            ("insert_clip", insertArgs("c2", start: second)),  // 和 c1 重叠
            ("delete_clip", ["clip": "c1", "ripple": "yes"]),  // 类型不对
            ("move_clip", ["clip": "c1", "track": "v9", "start": 0]),  // 轨道不存在
        ]
        for (i, (tool, args)) in bad.enumerated() {
            let message = try toolError(try await client.call(call(Int64(10 + i), tool, args)))
            #expect(message.contains("草稿和工程都没有改动"), "\(tool) \(args)：\(message)")
        }
        #expect(try await rig.endpoint.draft(id)?.document == before)
        #expect(try await rig.endpoint.draft(id)?.steps.count == 1)
        #expect(try rig.journalCount() == 1)
    }

    /// 用户在界面上剪了三步（直接进工程）；Agent 读工程、读变化、读日志跟上，自己的改动只在草稿里。
    @Test func readToolsFollowJournal() async throws {
        let rig = try await Rig()
        let client = try rig.connect()
        defer { client.close() }
        for (name, args) in [("insert_clip", insertArgs("c1", length: 4 * second)),
                             ("split_clip", ["clip": "c1", "at": .int(second), "newID": "c2"]),
                             ("delete_clip", ["clip": "c2", "ripple": true])] as [(String, [String: JSONValue])] {
            _ = try await rig.endpoint.perform(name: name, params: JSONValue.object(args).data, actor: "user")
        }

        let project = try structured(try await client.call(call(4, "read_project")))
        #expect(project["source"] == "project" && project["seq"] == 4 && project["clipCount"] == 1)
        #expect(project["duration"] == .int(second) && project["timeBase"] == .int(second))
        #expect(project["tracks"]?.arrayValue?.first?["clips"]?.arrayValue?.first?["id"] == "c1")
        _ = try structured(try await client.call(call(4, "insert_clip", insertArgs("c5", start: 5 * second))))
        let drafted = try structured(try await client.call(call(4, "read_project")))
        #expect(drafted["source"] == "draft" && drafted["seq"] == 4 && drafted["latestSeq"] == 4)
        #expect(drafted["clipCount"] == 2 && drafted["steps"] == 1 && drafted["draft"]?.intValue != nil)
        let real = try structured(try await client.call(call(4, "read_project", ["source": "project"])))
        #expect(real["source"] == "project" && real["clipCount"] == 1)

        let changes = try structured(try await client.call(call(5, "read_changes", ["after": 2])))
        #expect(changes["latestSeq"] == 4 && changes["more"] == false)
        let list = try #require(changes["changes"]?.arrayValue)
        #expect(list.map { $0["command"] } == ["split_clip", "delete_clip"])
        #expect(list.first?["actor"] == "user")
        #expect(list.first?["params"]?["newID"] == "c2" && list.first?["diff"]?["r"] != nil)
        let page = try structured(try await client.call(call(6, "read_changes", ["after": 0, "limit": 1])))
        #expect(page["changes"]?.arrayValue?.count == 1 && page["more"] == true)

        let tail = try structured(try await client.call(call(7, "read_journal", ["limit": 2])))
        #expect(tail["entries"]?.arrayValue?.map { $0["seq"] } == [3, 4])
        #expect(tail["more"] == true && tail["entries"]?.arrayValue?.first?["diff"] == nil)
        let earlier = try structured(try await client.call(call(8, "read_journal", ["before": 2])))
        #expect(earlier["entries"]?.arrayValue?.map { $0["seq"] } == [1])
        #expect(earlier["more"] == false)

        for args: [String: JSONValue] in [["after": -1], ["after": "x"], [:], ["after": 0, "limit": 0]] {
            #expect(try toolError(try await client.call(call(9, "read_changes", args))).hasPrefix("参数不对"))
        }
        #expect(try rig.journalCount() == 4)  // 读取和草稿都不进日志
    }

    /// read_project 带上文字片段的内容和登记过的素材（内核 #133 加的 add_text、import_asset）。
    @Test func readProjectShowsTextAndAssets() async throws {
        let rig = try await Rig(start: false, asset: false)  // a1 自己登记
        let media = MediaInfo(duration: 9 * second, width: 1920, height: 1080, frameDuration: second / 25,
                              variableFrameRate: false, codec: "avc1", bitDepth: 8, transfer: "BT.709",
                              primaries: "BT.709", matrix: "BT.709", rotation: 0, hasAudio: true)
        _ = try await rig.endpoint.perform(ImportAsset(asset: Asset(id: "a1", path: "/片/a1.mov", bookmark: Data(),
            size: 1, modified: 0, fingerprint: "00", media: media)), actor: "user")
        let text: [String: JSONValue] = ["track": "t1", "id": "x1", "start": 0, "end": .int(second),
                                         "title": ["text": "开场", "x": 500, "y": 800, "size": 64]]
        #expect(await rig.tools.call("add_text", arguments: text, actor: "agent:t")?.isError == false)
        let result = try #require(await rig.tools.call("read_project", arguments: [:], actor: "agent:t"))
        let project = try #require(result.structured)
        #expect(project["source"] == "draft")
        #expect(project["tracks"]?.arrayValue?.first?["clips"]?.arrayValue?.first?["text"] == "开场")
        #expect(project["assets"] == [] && project["assetCount"] == 1)  // 文字片段不用素材；a1 登记了还没放上去
        let all = try #require(await rig.tools.call("read_assets", arguments: [:], actor: "agent:t")?.structured)
        #expect(all["assets"] == [["id": "a1", "path": "/片/a1.mov", "duration": .int(9 * second)]] && all["more"] == false)
    }

    /// read_project 的片段就是内核编码的整条（变换、关键帧、蒙版都在；以后 Clip 加字段这里不用改），另带 end；
    /// 画布没定过的标明按素材推算。
    @Test func readProjectGivesWholeClipsAndTheCanvas() async throws {
        let rig = try await Rig(start: false)
        _ = try await rig.endpoint.perform(name: "insert_clip", params: JSONValue.object(insertArgs("c1")).data, actor: "user")
        for (name, args) in [("set_transform", #"{"clip":"c1","x":250,"scale":1500}"#),
                             ("set_keyframe", #"{"clip":"c1","property":"opacity","t":0,"v":0}"#),
                             ("set_mask", #"{"clip":"c1","shape":"ellipse","x":500,"y":400,"w":300,"h":300}"#)] {
            _ = try await rig.endpoint.perform(name: name, params: Data(args.utf8), actor: "user")
        }
        let project = try #require(await rig.tools.call("read_project", arguments: [:], actor: "agent:t")?.structured)
        var read = try #require(project["tracks"]?.arrayValue?.first?["clips"]?.arrayValue?.first?.objectValue)
        #expect(read.removeValue(forKey: "end") == .int(second))
        let clip = try #require(await rig.endpoint.currentState().document.tracks.first?.clips.first)
        #expect(JSONValue.object(read) == (try JSONValue.parse(CanonicalJSON.encode(clip))))
        #expect(read["mask"] != nil && read["keys"] != [:] && read["transform"]?["scale"] == 1500)
        let canvas: [String: JSONValue] = ["width": 1920, "height": 1080, "frameDuration": ["value": 1, "timescale": 25]]
        #expect(project["canvas"] == .object(canvas.merging(["inferred": false]) { a, _ in a }))  // 第一次插入时定下的
        // 老工程没定过画布：给按素材推算的，标明 inferred。
        let now = await rig.endpoint.currentState().document
        var old = try #require(try JSONValue.parse(JSONEncoder().encode(now)).objectValue)
        old["canvas"] = nil
        let probe = ProbeEndpoint(engine: rig.endpoint)
        probe.show(try JSONDecoder().decode(Document.self, from: JSONValue.object(old).data))
        let oldProject = try #require(await AgentTools(endpoint: probe).call("read_project", arguments: ["source": "project"],
                                                                              actor: "agent:t")?.structured)
        #expect(oldProject["canvas"] == .object(canvas.merging(["inferred": true]) { a, _ in a }))
    }

    /// 长工程分页读：每轨最多 limit 条，more 和 next 接着读；按范围读时，范围开头之前开始、到范围里才结束的那一条
    /// 也带上。
    @Test func readProjectPagesThroughALongTrack() async throws {
        let rig = try await Rig(start: false)
        for k in 0..<5 {  // c0…c4，各 1 秒，首尾相接
            _ = try await rig.endpoint.perform(name: "insert_clip",
                                               params: JSONValue.object(insertArgs("c\(k)", start: Ticks(k) * second)).data,
                                               actor: "user")
        }
        func read(_ args: [String: JSONValue]) async throws -> (ids: [String], track: JSONValue) {
            let p = try #require(await rig.tools.call("read_project", arguments: args, actor: "agent:t")?.structured)
            let track = try #require(p["tracks"]?.arrayValue?.first)
            return (track["clips"]?.arrayValue?.compactMap { $0["id"]?.stringValue } ?? [], track)
        }
        var pages: [[String]] = []
        var page = try await read(["limit": 2])
        while true {
            pages.append(page.ids)
            guard page.track["more"] == true, let next = page.track["next"] else { break }
            page = try await read(["track": "v1", "from": next, "limit": 2])
        }
        #expect(pages == [["c0", "c1"], ["c2", "c3"], ["c4"]])
        #expect(try await read(["from": .int(second + second / 2), "to": .int(2 * second + second / 2)]).ids == ["c1", "c2"])
        #expect(try await read(["from": .int(2 * second), "to": .int(3 * second)]).ids == ["c2"])  // 端点不算交叠
        #expect(await rig.tools.call("read_project", arguments: ["track": "v9"], actor: "agent:t")?.isError == true)
    }

    /// 素材比片段多得多：read_project 一页里只有用到的那几个；全部素材用 read_assets 按 id 分页读。
    /// 套着的 LUT 也算这一页用到的素材，素材里带格子边长。
    @Test func readProjectListsTheLUTsInUse() async throws {
        let rig = try await Rig(start: false)  // 已登记 a1
        let cube = MediaInfo(duration: 0, width: 0, height: 0, frameDuration: 0, variableFrameRate: false, codec: "",
                             bitDepth: 0, transfer: "", primaries: "", matrix: "", rotation: 0, hasAudio: false, lut: 33)
        let commands: [any EditCommand] = [
            ImportAsset(asset: Asset(id: "l1", path: "/调色/l1.cube", bookmark: Data(), size: 1, modified: 0, fingerprint: "1",
                                     media: cube)),
            InsertClip(track: "v1", clip: Clip(id: "c", asset: "a1", sourceIn: 0, sourceOut: second, start: 0)),
            SetLUT(clips: ["c"], lut: "l1"),
        ]
        for c in commands { _ = try await rig.endpoint.perform(c, actor: "user") }
        let page = try #require(await rig.tools.call("read_project", arguments: [:], actor: "agent:t")?.structured)
        let assets = page["assets"]?.arrayValue ?? []
        #expect(assets.compactMap { $0["id"]?.stringValue } == ["a1", "l1"])
        #expect(assets.first?["lut"] == nil && assets.last?["lut"] == 33)
    }

    @Test func readProjectShowsOnlyTheAssetsItUses() async throws {
        let rig = try await Rig(start: false)  // 已登记 a1
        for k in 0..<31 {
            _ = try await rig.endpoint.perform(ImportAsset(asset: Asset(id: String(format: "b%02d", k), path: "/片/b\(k).mov",
                bookmark: Data(), size: 1, modified: 0, fingerprint: "\(k)", media: MediaInfo(duration: second, width: 1920,
                height: 1080, frameDuration: second / 25, variableFrameRate: false, codec: "avc1", bitDepth: 8,
                transfer: "BT.709", primaries: "BT.709", matrix: "BT.709", rotation: 0, hasAudio: false))), actor: "user")
        }
        for (k, asset) in ["b07", "a1", "b07"].enumerated() {
            let args: JSONValue = ["track": "v1", "clip": ["id": .string("c\(k)"), "asset": .string(asset), "in": 0,
                                                           "out": .int(second), "start": .int(Ticks(k) * second)]]
            _ = try await rig.endpoint.perform(name: "insert_clip", params: args.data, actor: "user")
        }
        let page = try #require(await rig.tools.call("read_project", arguments: ["limit": 2], actor: "agent:t")?.structured)
        #expect(page["assets"]?.arrayValue?.compactMap { $0["id"]?.stringValue } == ["a1", "b07"] && page["assetCount"] == 32)
        let window = try #require(await rig.tools.call("read_project", arguments: ["from": .int(2 * second)],
                                                       actor: "agent:t")?.structured)
        #expect(window["assets"]?.arrayValue?.compactMap { $0["id"]?.stringValue } == ["b07"])

        var pages: [[String]] = []
        var args: [String: JSONValue] = ["limit": 8]
        while true {
            let r = try #require(await rig.tools.call("read_assets", arguments: args, actor: "agent:t")?.structured)
            pages.append(r["assets"]?.arrayValue?.compactMap { $0["id"]?.stringValue } ?? [])
            #expect(r["assetCount"] == 32)
            guard r["more"] == true, let next = r["next"] else { break }
            args["after"] = next
        }
        // 32 个正好 4 页：最后一页 more 为假，不多读一页空的。
        #expect(pages.map(\.count) == [8, 8, 8, 8])
        #expect(pages.joined().elementsEqual(["a1"] + (0..<31).map { String(format: "b%02d", $0) }))
    }

    /// 回归：读高水位和读这一页之间别的连接提交了，这一页也不越过高水位，more 和下一页对得上（Codex 评审 #132）。
    @Test func readChangesStaysWithinItsHighWaterMark() async throws {
        let engine = try Engine.open(try scratchDirectory() + "/p.sqlite")
        try await registerTestAsset(engine)
        _ = try await engine.perform(name: "insert_clip", params: JSONValue.object(insertArgs("c1")).data, actor: "user")
        let tools = AgentTools(endpoint: RacingEndpoint(engine: engine, interleave: .object(insertArgs("c2", start: second))))
        let first = try await readChanges(tools, after: 1)
        #expect(first["latestSeq"] == 2 && first["more"] == false)
        #expect(first["changes"]?.arrayValue?.map { $0["seq"] } == [2])
        #expect(await engine.lastSeq == 3)  // 插进来的那条下一页读到
        let next = try await readChanges(tools, after: 2)
        #expect(next["latestSeq"] == 3 && next["changes"]?.arrayValue?.map { $0["seq"] } == [3])
        let ahead = try await readChanges(tools, after: 9)
        #expect(ahead["changes"]?.arrayValue == [] && ahead["more"] == false)
    }

    private func readChanges(_ tools: AgentTools, after: Int64) async throws -> JSONValue {
        let result = try #require(await tools.call("read_changes", arguments: ["after": .int(after)], actor: "agent:t"))
        return try #require(result.structured)
    }

    /// 撤销、重做只管调用者自己的草稿：用户直接改的工程、别的 Agent 的草稿都不碰，也不进日志。
    @Test func undoRedoOnlyTouchTheCallersDraft() async throws {
        let rig = try await Rig()
        let client = try rig.connect()
        defer { client.close() }
        #expect(try structured(try await client.call(call(1, "undo", client: "codex")))["done"] == false)
        _ = try structured(try await client.call(call(2, "insert_clip", insertArgs("c1"), client: "codex")))
        _ = try await rig.endpoint.perform(name: "insert_clip", params: JSONValue.object(insertArgs("u1", track: "v2")).data,
                                           actor: "user")
        #expect(try structured(try await client.call(call(3, "undo", client: "probe")))["done"] == false)
        let undo = try structured(try await client.call(call(4, "undo", client: "codex")))
        #expect(undo["done"] == true && undo["steps"] == 0 && undo["diff"]?["r"] != nil)
        let redo = try structured(try await client.call(call(5, "redo", client: "codex")))
        #expect(redo["done"] == true && redo["steps"] == 1)
        #expect(try structured(try await client.call(call(6, "redo", client: "codex")))["done"] == false)
        #expect(await rig.endpoint.document().clipCount == 1)  // 工程里只有用户那一个
        #expect(try await rig.endpoint.entries(after: 1, limit: 10).map(\.actor) == ["user"])
    }

    @Test func mediaToolsSayWhenNotAttached() async throws {
        let rig = try await Rig()
        let client = try rig.connect()
        defer { client.close() }
        let missing: [(String, [String: JSONValue], String)] = [
            ("read_frame", ["at": 0], "FrameProvider"),
            ("import_media", ["path": "/片/a.mov"], "AssetImporter"),
            ("export_video", [:], "ExportProvider"),
        ]
        for (tool, args, proto) in missing {
            let message = try toolError(try await client.call(call(1, tool, args)))
            #expect(message.contains("还没接上") && message.contains(proto))
        }
        // 没接上的工具不影响别的。
        _ = try structured(try await client.call(call(2, "read_project")))
        #expect(try rig.journalCount() == 1)
    }

    @Test func mediaToolsUseAttachedProviders() async throws {
        let rig = try await Rig()
        rig.media.frames = FakeFrames()
        rig.media.importer = FakeImporter()
        rig.media.exporter = FakeExporter()
        let client = try rig.connect()
        defer { client.close() }

        let frame = try result(try await client.call(call(1, "read_frame", ["at": .int(second), "maxDimension": 640])))
        let image = try #require(frame["content"]?.arrayValue?.first)
        #expect(image["type"] == "image" && image["mimeType"] == "image/png")
        #expect(image["data"] == .string(Data([0x89, 0x50, 0x4E, 0x47]).base64EncodedString()))
        #expect(frame["structuredContent"]?["width"] == 640)

        // 导入进草稿；不给位置时接在草稿里那条轨道的末尾（工具层换算成绝对位置）。
        _ = try structured(try await client.call(call(2, "insert_clip", insertArgs("c1", length: 3 * second), client: "codex")))
        let imported = try structured(try await client.call(call(2, "import_media", ["path": "/片/a.mov"], client: "codex")))
        #expect(imported["clipIds"] == ["imp2"] && imported["at"] == .int(3 * second) && imported["steps"] == 3)
        let elsewhere = try structured(try await client.call(call(2, "import_media", ["path": "/片/b.mov", "track": "v2"],
                                                                 client: "codex")))
        #expect(elsewhere["track"] == "v2" && elsewhere["at"] == 0 && elsewhere["steps"] == 5)
        #expect(try rig.journalCount() == 1)
        #expect(try toolError(try await client.call(call(3, "import_media", ["path": "相对/a.mov"]))).hasPrefix("参数不对"))

        let exported = try structured(try await client.call(call(4, "export_video", ["path": "/成片/b.mp4"])))
        #expect(exported["path"] == "/成片/b.mp4" && exported["bytes"] == 1024)
        #expect(exported["duration"] == 1.5 && exported["elapsed"] == 0.25 && exported["seconds"] == nil)
    }
}
