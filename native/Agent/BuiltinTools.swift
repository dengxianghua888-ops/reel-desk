// 固定工具：不是由命令生成的那几条（草稿的提交、读取、rebase、丢弃在 DraftTools.swift）。
// - 读取：读工程（默认读调用者的草稿）、读某一步之后的变化（带差异，给 Agent 同步用）、读日志（最近几步）。
//   都只读，不进日志。读日志只按序号取一段，耗时不随历史长度涨（不变量第 1 条）。
// - 读工程：片段用内核的规范编码整条给（变换、音量、关键帧、蒙版、模糊……以后加的字段自动带上，不在这里挑），
//   另带算好的 end；画布没定过的给按素材推算的那个。长工程按范围读：每轨按 start 二分找到起点，最多 limit 条，
//   读多少条就花多少，不随工程长度涨（第 1 条）。素材只给这一页片段用到的；全部素材用 read_assets 分页读。
// - 撤销、重做：只管调用者自己的草稿，落盘后才返回。采用以后的撤销是用户在界面上做的事。
// - 媒体：取画面、导入素材、导出。由媒体线实现、界面线接上（`MediaHooks`），没接上回清楚的错误。导入
//   也进草稿；取画面和读工程一样默认看草稿（source 填 project 看工程）；导出只导工程（已采用的部分）。
import Foundation
import Kernel

struct BuiltinTool: Sendable {
    let name: String
    let title: String
    let description: String
    let schema: JSONValue
    let readOnly: Bool
    let run: @Sendable (AgentTools, ToolArguments, String) async throws -> ToolResult

    var json: JSONValue {
        ["name": .string(name), "title": .string(title), "description": .string(description), "inputSchema": schema,
         "annotations": ["title": .string(title), "readOnlyHint": .bool(readOnly), "openWorldHint": false]]
    }

    static let all: [BuiltinTool] = [
        readProject, readAssets, readChanges, readJournal, undo, redo, DraftTools.propose, DraftTools.readDraft,
        DraftTools.rebaseDraft, DraftTools.discardDraft, DraftTools.awaitReview, readFrame, importMedia, exportVideo,
        TranscriptTools.transcribe, TranscriptTools.readTranscript, TranscriptTools.deleteWords,
    ]

    static func schema(_ properties: [String: JSONValue], required: [String] = []) -> JSONValue {
        ["type": "object", "properties": .object(properties), "required": .array(required.map { .string($0) }),
         "additionalProperties": false]
    }

    static func composite(name: String, title: String, description: String, schema: JSONValue, discarded: Bool = false,
                          run: @escaping @Sendable (AgentTools, ToolArguments, String, ToolRequest) async throws -> ToolResult) -> BuiltinTool {
        BuiltinTool(name: name, title: title, description: description, schema: ToolArguments.withRequestKey(schema),
                    readOnly: false) { tools, args, actor in
            let request = try args.toolRequest(name)
            func replay() async throws -> ToolResult? {
                guard let key = request.key, let r = try await tools.endpoint.toolReplay(
                    actor: actor, key: key, tool: name, arguments: request.arguments) else { return nil }
                return try AgentTools.compositeReceipt(r, discarded: discarded)
            }
            if let replay = try await replay() { return replay }
            let result: Result<ToolResult, any Error>
            do { result = .success(try await run(tools, args, actor, request)) } catch { result = .failure(error) }
            if case .success(let r) = result, !r.isError { return r }
            // 计划遇到变化而提前拒绝时，另一条调用可能已经提交了同一个请求。
            return try await replay() ?? result.get()
        }
    }

    static let seqProperty: JSONValue = ["type": "integer", "minimum": 0]

    // MARK: 读取

    static let readProject = BuiltinTool(
        name: "read_project", title: "读工程",
        description: "读时间线：各轨道的片段、这些片段用到的素材和画布，时间单位是 flick（timeBase 个 flick 等于 1 秒）。"
            + "片段是整条记录（id、asset、in、out、start、title、transform、volume、keys、mask、blur），另带算好的 end，"
            + "文字片段带 text。默认读你的草稿（工程加上你还没提交的改动，source 为 draft，seq 是草稿的基线）；"
            + "没有打开的草稿，或 source 填 project，读工程本身（seq 是读的时候日志到了第几步）。latestSeq 是日志"
            + "最后一步。不会一次吐出整条长工程：每轨最多 limit 条（不给是 200），某轨 more 为真时，track 填那一轨、"
            + "from 填它的 next 接着读，直到 more 为假；只看一段就给 from、to，只给和 [from, to) 有交叠的片段"
            + "（范围开头之前开始、到范围里才结束的那一条也在）。canvas 是成片的宽高和帧时长，inferred 为真表示还没定过、"
            + "是按素材推算的。assets 只有这一页片段用到的素材（id、路径、时长），assetCount 是登记过的素材总数；"
            + "要看全部素材（比如找还没放上时间线的）用 read_assets。动手前先读它拿片段 id。",
        schema: schema(["source": sourceProperty, "track": ["type": "string", "minLength": 1],
                        "from": ["type": "integer", "minimum": 0, "default": 0], "to": ["type": "integer", "minimum": 1],
                        "limit": ["type": "integer", "minimum": 1, "maximum": 500, "default": 200]]),
        readOnly: true
    ) { tools, args, actor in
        let window = ProjectWindow(track: try args.optionalString("track"),
                                   from: try args.int("from", default: 0, in: 0...Int64.max),
                                   to: try args.int("to", default: Int64.max, in: 1...Int64.max),
                                   limit: Int(try args.int("limit", default: 200, in: 1...500)))
        let view = try await source(tools, args, actor: actor)
        return .ok(try projectJSON(view.document, seq: view.seq, window: window, extra: view.extra))
    }

    static let readAssets = BuiltinTool(
        name: "read_assets", title: "读素材",
        description: "按 id 列出登记过的全部素材（id、路径、时长），每页最多 limit 条（不给是 200）；more 为真时 after"
            + " 填 next 接着读。read_project 只给那一页片段用到的素材，找还没放上时间线的素材用这个。默认读你的草稿，"
            + "source 填 project 读工程本身。",
        schema: schema(["source": sourceProperty, "after": ["type": "string", "description": "上一页的 next"],
                        "limit": ["type": "integer", "minimum": 1, "maximum": 500, "default": 200]]),
        readOnly: true
    ) { tools, args, actor in
        let after = try args.optionalString("after") ?? ""
        let limit = Int(try args.int("limit", default: 200, in: 1...500))
        let view = try await source(tools, args, actor: actor)
        let assets = view.document.assets
        // 取 after 之后最小的 limit + 1 个 id（多一个看还有没有）：内核的有序索引二分找起点，不扫素材表。
        let page = view.document.assetIDs(after: after, limit: limit + 1)
        let more = page.count > limit
        let shown = page.prefix(limit)
        let result: [String: JSONValue] = [
            "seq": .int(view.seq), "assets": .array(shown.compactMap { assets[$0].map(assetJSON) }),
            "assetCount": .int(Int64(assets.count)), "more": .bool(more), "next": more ? .string(shown.last!) : .null]
        return .ok(.object(result.merging(view.extra) { a, _ in a }.filter { $0.value != .null }))
    }

    /// LUT 素材带上格子边长：Agent 按它认出哪些能拿去 set_lut。
    static func assetJSON(_ a: Asset) -> JSONValue {
        var json: [String: JSONValue] = ["id": .string(a.id), "path": .string(a.path), "duration": .int(a.media.duration)]
        if let lut = a.media.lut { json["lut"] = .int(Int64(lut)) }
        return .object(json)
    }

    /// 读工程的范围：哪一轨（nil 是全部）、和 [from, to) 交叠的片段、每轨最多几条。
    struct ProjectWindow {
        var track: String?
        var from: Ticks = 0
        var to: Ticks = .max
        var limit = 200
    }

    static let sourceProperty: JSONValue = ["type": "string", "enum": ["draft", "project"], "default": "draft"]

    /// 读哪份文档：source 为 draft（默认）且调用者有打开的草稿时是草稿（seq 是草稿的基线），否则是工程本身
    /// （seq 是读的时候日志到了第几步）。`extra` 说明读的是哪份，草稿过期时带一句提示。`basis` 标出这份文档：
    /// 草稿是 `DraftView.basis`，工程是 `currentState` 的 basis，都带作品；之后要按读到的位置改（删词）时原样交回，
    /// 对不上就是文档变了、或者换了作品。
    static func source(_ tools: AgentTools, _ args: ToolArguments, actor: String) async throws
        -> (document: Document, seq: Int64, extra: [String: JSONValue], basis: String) {
        let source = try args.optionalString("source") ?? "draft"
        guard ["draft", "project"].contains(source) else { throw ToolArgumentError(message: "source 只能是 draft 或 project") }
        let state = await tools.endpoint.currentState()
        var note: String?
        if source == "draft", let id = await tools.endpoint.openDraft(of: actor),
           let view = try await tools.endpoint.draft(id) {
            if let doc = view.document {
                return (doc, view.baseline, ["source": "draft", "draft": .int(id), "steps": .int(Int64(view.steps.count)),
                                             "latestSeq": .int(state.seq)], view.basis)
            }
            note = "你的草稿 \(id) 过期了，下面是工程本身；先 rebase_draft 或 discard_draft"
        }
        return (state.document, state.seq, ["source": "project", "latestSeq": .int(state.seq),
                                             "note": note.map { .string($0) } ?? .null], state.basis)
    }

    static let readChanges = BuiltinTool(
        name: "read_changes", title: "读某一步之后的变化",
        description: "读日志里序号大于 after 的各步，每步带命令、参数、执行者和差异。用来同步别人（比如界面上"
            + "的用户）在你上次读之后改了什么；more 为真时用最后一条的 seq 接着读。",
        schema: schema(["after": seqProperty, "limit": ["type": "integer", "minimum": 1, "maximum": 500, "default": 100]],
                       required: ["after"]),
        readOnly: true
    ) { tools, args, _ in
        let after = try args.int("after", in: 0...Int64.max)
        let limit = try args.int("limit", default: 100, in: 1...500)
        // 先定高水位，这一页只读到它为止：两次调用之间别的连接可能又提交了几条，读多了会和 latestSeq、
        // more 对不上（报「读完了」其实还有）。日志只追加，不超过高水位的各条不会再变。
        let latest = await tools.endpoint.lastSeq
        let count = min(limit, latest - min(after, latest))
        var list: [JournalEntry] = []
        if count > 0 { list = try await tools.endpoint.entries(after: after, limit: Int(count)) }
        let changes: [JSONValue] = list.map {
            ["seq": .int($0.seq), "command": .string($0.name), "actor": .string($0.actor), "at": .int($0.at),
             "params": AgentTools.embedded($0.params), "diff": AgentTools.embedded($0.diff)]
        }
        return .ok(["after": .int(after), "latestSeq": .int(latest), "changes": .array(changes),
                    "more": .bool((list.last?.seq ?? after) < latest)])
    }

    static let readJournal = BuiltinTool(
        name: "read_journal", title: "读日志",
        description: "读最近几步的日志（谁、什么时候、做了什么命令、参数），从旧到新。给 before 就读这一步"
            + "之前的；more 为真表示更早还有。at 是 Unix 毫秒。",
        schema: schema(["limit": ["type": "integer", "minimum": 1, "maximum": 200, "default": 20],
                        "before": ["type": "integer", "minimum": 1]]),
        readOnly: true
    ) { tools, args, _ in
        let limit = try args.int("limit", default: 20, in: 1...200)
        let before = try args.optionalInt("before", in: 1...Int64.max)
        let latest = await tools.endpoint.lastSeq
        let upper = min(latest, (before ?? Int64.max) - 1)
        let from = max(0, upper - limit)
        var list: [JournalEntry] = []
        if upper > from { list = try await tools.endpoint.entries(after: from, limit: Int(upper - from)) }
        let entries: [JSONValue] = list.map {
            ["seq": .int($0.seq), "at": .int($0.at), "actor": .string($0.actor), "command": .string($0.name),
             "params": AgentTools.embedded($0.params)]
        }
        return .ok(["latestSeq": .int(latest), "entries": .array(entries), "more": .bool(from > 0)])
    }

    /// 文档摘要。时间都是整数 flick。
    static func projectJSON(_ doc: Document, seq: Int64, window: ProjectWindow = ProjectWindow(),
                            extra: [String: JSONValue] = [:]) throws -> JSONValue {
        if let id = window.track, !doc.tracks.contains(where: { $0.id == id }) {
            throw ToolArgumentError(message: "没有轨道 \(id)")
        }
        var end: Ticks = 0
        var tracks: [JSONValue] = []
        var used = Set<String>()  // 这一页片段用到的素材，套的 LUT 也算
        for t in doc.tracks {
            end = max(end, t.end)
            guard window.track == nil || window.track == t.id else { continue }
            // 一轨里的片段按 start 升序、互不重叠，所以 end 也升序：二分找第一条结束在 from 之后的。
            var i = 0, hi = t.clips.count
            while i < hi {
                let mid = (i + hi) / 2
                if t.clips[mid].end <= window.from { i = mid + 1 } else { hi = mid }
            }
            var clips: [JSONValue] = []
            while i < t.clips.count, t.clips[i].start < window.to, clips.count < window.limit {
                clips.append(try clipJSON(t.clips[i]))
                t.clips[i].forEachAsset { used.insert($0) }
                i += 1
            }
            let more = i < t.clips.count && t.clips[i].start < window.to
            tracks.append(.object(["id": .string(t.id), "end": .int(t.end), "clipCount": .int(Int64(t.clips.count)),
                                   "clips": .array(clips), "more": .bool(more),
                                   "next": more ? .int(t.clips[i].start) : .null].filter { $0.value != .null }))
        }
        let assets = used.sorted().compactMap { doc.assets[$0].map(assetJSON) }
        let summary: [String: JSONValue] = [
            "seq": .int(seq), "timeBase": .int(TimeBase.perSecond), "duration": .int(end),
            "durationSeconds": .double(Double(end) / Double(TimeBase.perSecond)),
            "clipCount": .int(Int64(doc.clipCount)), "tracks": .array(tracks), "assets": .array(assets),
            "assetCount": .int(Int64(doc.assets.count)),
            "canvas": try canvasJSON(doc)]
        return .object(summary.merging(extra) { a, _ in a }.filter { $0.value != .null })
    }

    /// 一条片段：内核的规范编码整条（和日志用的同一套），另带算好的 end；文字片段带 text（就是 title.text，
    /// 方便读）。
    static func clipJSON(_ clip: Clip) throws -> JSONValue {
        var c = try JSONValue.parse(CanonicalJSON.encode(clip)).objectValue ?? [:]
        c["end"] = .int(clip.end)
        if let title = clip.title { c["text"] = .string(title.text) }
        return .object(c)
    }

    /// 成片画布：定过的照原样，没定过的是按素材推算的（`renderCanvas`，inferred 为真）；时间线上没有画面时没有。
    static func canvasJSON(_ doc: Document) throws -> JSONValue {
        guard let canvas = doc.renderCanvas else { return .null }
        var c = try JSONValue.parse(CanonicalJSON.encode(canvas)).objectValue ?? [:]
        c["inferred"] = .bool(doc.canvas == nil)
        return .object(c)
    }

    // MARK: 撤销、重做

    static let undo = BuiltinTool(
        name: "undo", title: "撤销",
        description: "撤销你草稿里的上一步。只管你自己还没提交的草稿，不碰工程和别人的改动；已采用的改动只有用户"
            + "能在界面上撤销。落盘后才返回；done 为假表示没有可撤销的。",
        schema: ToolArguments.withRequestKey(schema([:])), readOnly: false
    ) { tools, args, actor in
        stepResult(try await tools.endpoint.undoInDraft(actor: actor, requestKey: args.requestKey()),
                   none: "草稿里没有可撤销的步骤")
    }

    static let redo = BuiltinTool(
        name: "redo", title: "重做",
        description: "重做你草稿里刚撤销的一步。落盘后才返回；done 为假表示没有可重做的。",
        schema: ToolArguments.withRequestKey(schema([:])), readOnly: false
    ) { tools, args, actor in
        stepResult(try await tools.endpoint.redoInDraft(actor: actor, requestKey: args.requestKey()),
                   none: "草稿里没有可重做的步骤")
    }

    static func stepResult(_ receipt: DraftReceipt?, none: String) -> ToolResult {
        guard let receipt, case .object(var o) = AgentTools.draftReceiptJSON(receipt) else {
            return .ok(["done": false, "reason": .string(none)])
        }
        o["done"] = true
        return .ok(.object(o))
    }

    // MARK: 媒体（媒体线实现、界面线接上）

    static func notAttached(_ what: String, _ proto: String) -> ToolResult {
        .failure("「\(what)」还没接上：这版应用没有接媒体线的 \(proto)，这个工具暂时不能用。其余工具照常可用。")
    }

    static let readFrame = BuiltinTool(
        name: "read_frame", title: "取画面",
        description: "取时间线 at（flick）处合成后的一帧图片，长边不超过 maxDimension 像素。和 read_project 一样默认看"
            + "你的草稿（含还没采用的改动，source 为 draft）；没有打开的草稿，或 source 填 project，看工程本身。",
        schema: schema(["at": seqProperty, "maxDimension": ["type": "integer", "minimum": 16, "maximum": 4096,
                                                            "default": 1024], "source": sourceProperty],
                       required: ["at"]),
        readOnly: true
    ) { tools, args, actor in
        guard let frames = tools.media.frames else { return notAttached("取画面", "FrameProvider") }
        let at = try args.int("at", in: 0...Int64.max)
        let maxDimension = try args.int("maxDimension", default: 1024, in: 16...4096)
        let view = try await source(tools, args, actor: actor)
        let image = try await frames.frame(view.document, at: at, maxDimension: Int(maxDimension))
        var info: [String: JSONValue] = ["at": .int(at), "width": .int(Int64(image.width)),
                                         "height": .int(Int64(image.height)), "mimeType": .string(image.mimeType)]
        for key in ["source", "draft", "note"] where view.extra[key] != nil && view.extra[key] != .null {
            info[key] = view.extra[key]
        }
        return ToolResult(content: [["type": "image", "data": .string(image.data.base64EncodedString()),
                                     "mimeType": .string(image.mimeType)],
                                    ["type": "text", "text": .string(JSONValue.object(info).text)]],
                          structured: .object(info), isError: false)
    }

    static let importMedia = composite(
        name: "import_media", title: "导入素材",
        description: "把一个素材文件（绝对路径）登记并放上时间线，放进你的草稿（和命令一样，提交、采用后才进工程）："
            + "track 指定轨道，不给放 v1；at（flick）指定位置，不给接在那条轨道末尾。图片（PNG、JPEG、HEIC）放 3 秒，"
            + "出点可以用 trim_clip 拖得更长。原片只读。落盘后才返回。",
        schema: schema(["path": ["type": "string"], "track": ["type": "string"], "at": seqProperty], required: ["path"])
    ) { tools, args, actor, request in
        var request = request
        guard let importer = tools.media.importer else { return notAttached("导入素材", "AssetImporter") }
        let path = try args.string("path")
        guard path.hasPrefix("/") else { throw ToolArgumentError(message: "path 要是绝对路径") }
        let track = try args.optionalString("track") ?? "v1"
        // 「接在末尾」在这里换算成绝对位置再交给导入方（内核命令只收绝对的参数）。
        let view = try await source(tools, ToolArguments([:]), actor: actor)
        let doc = view.document
        let at = try args.optionalInt("at", in: 0...Int64.max) ?? (doc.tracks.first { $0.id == track }?.end ?? 0)
        let plan = try await importer.plan(ImportRequest(path: path, track: track, at: at, document: doc))
        request.extra = JSONValue.object(["clipIds": .array(plan.clipIDs.map { .string($0) }), "track": .string(track),
                                          "at": .int(at), "note": plan.note.map { .string($0) } ?? .null]).text
        do {
            let commands = try plan.commands.map { (name: type(of: $0).name, params: try CanonicalJSON.encode($0)) }
            guard let r = try await tools.endpoint.performInDraft(commands, actor: actor, basis: view.basis, request: request) else {
                return .failure("导入没成：你的草稿或工程刚变了，请重试")
            }
            return try AgentTools.compositeReceipt(r)
        } catch {
            var hint = ""
            if case KernelError.draftFull? = error as? KernelError { hint = "。" + DraftTools.whenFull }
            return .failure("导入没成，草稿和工程都没有改动：\(AgentTools.describe(error))" + hint)
        }
    }

    static let exportVideo = BuiltinTool(
        name: "export_video", title: "导出",
        description: "把工程导出成片，写完才返回。只导已采用的部分，不含草稿里还没采用的改动：先 propose，等用户"
            + "采用（工程开了自动采用时提交就采用）再导出。path 不给就用应用的默认位置，preset 不给用默认预设。不改工程。"
            + "结果里 duration 是成片时长（秒），elapsed 是这次导出用了几秒。",
        schema: schema(["path": ["type": "string"], "preset": ["type": "string"]]),
        readOnly: false
    ) { tools, args, actor in
        guard let exporter = tools.media.exporter else { return notAttached("导出", "ExportProvider") }
        let request = ExportRequest(path: try args.optionalString("path"), preset: try args.optionalString("preset"))
        let r = try await exporter.export(request, actor: actor)
        return .ok(["path": .string(r.path), "duration": r.duration.map { .double($0) } ?? .null,
                    "elapsed": r.elapsed.map { .double($0) } ?? .null, "bytes": r.bytes.map { .int($0) } ?? .null])
    }
}
