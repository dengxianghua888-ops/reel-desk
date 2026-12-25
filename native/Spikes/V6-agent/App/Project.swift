// V6 验证 · 工程文档和命令登记表。
// 命令分两步：plan 只读文档、校验参数、算出改动；日志落盘后才 apply。
// 所以日志写失败时文档不变，报过成功的改动一定在日志里。
import Darwin

struct Asset { let id: String; let path: String; let size: Int64; let mtime: Double; let duration: Double? }

/// 视频轨上的一段：时间线 [start, start + (sourceOut - sourceIn))；sourceOut 为 nil 表示到素材结尾（时长未知）。
struct Clip { let id: String; let assetId: String; var start: Double; var sourceIn: Double; var sourceOut: Double? }

struct TextItem { let id: String; var text: String; var start: Double; var duration: Double }

final class Project {
    var assets: [Asset] = []
    var clips: [Clip] = []  // 视频轨 V1，按 start 排序
    var texts: [TextItem] = []  // 文字轨 T1
    var nextId = 1

    func peekId(_ prefix: String, _ offset: Int = 0) -> String { "\(prefix)\(nextId + offset)" }

    func end(of c: Clip) -> Double? { c.sourceOut.map { c.start + $0 - c.sourceIn } }

    func json(of c: Clip) -> JSON {
        let path = assets.first { $0.id == c.assetId }?.path ?? ""
        return ["id": .string(c.id), "asset": .string(c.assetId), "path": .string(path), "start": .number(c.start),
                "end": end(of: c).json, "sourceIn": .number(c.sourceIn), "sourceOut": c.sourceOut.json]
    }
    func json(of t: TextItem) -> JSON {
        ["id": .string(t.id), "text": .string(t.text), "start": .number(t.start), "end": .number(t.start + t.duration)]
    }
    func json(of a: Asset) -> JSON {
        ["id": .string(a.id), "path": .string(a.path), "size": .number(Double(a.size)), "mtime": .number(a.mtime),
         "duration": a.duration.json]
    }

    /// 视频轨的结尾；有一段时长未知就返回 nil。
    var videoEnd: Double? {
        var e = 0.0
        for c in clips { guard let ce = end(of: c) else { return nil }; e = max(e, ce) }
        return e
    }

    func snapshot() -> JSON {
        let textEnd = texts.map { $0.start + $0.duration }.max() ?? 0
        return ["tracks": [["id": "V1", "kind": "video", "clips": .array(clips.map(json(of:)))],
                           ["id": "T1", "kind": "text", "clips": .array(texts.map(json(of:)))]],
                "assets": .array(assets.map(json(of:))),
                "duration": videoEnd.map { .number(max($0, textEnd)) } ?? .null]
    }
}

/// 一次改动。diff 进日志，apply 只在落盘之后调用，不会失败。
enum Change {
    case importAsset(Asset, Clip)
    case split(before: Clip, left: Clip, right: Clip)
    case removeClip(Clip, index: Int)
    case removeText(TextItem, index: Int)
    case addText(TextItem)

    func apply(to p: Project) {
        switch self {
        case .importAsset(let a, let c):
            p.assets.append(a); p.clips.append(c); p.nextId += 2
        case .split(let before, let left, let right):
            if let i = p.clips.firstIndex(where: { $0.id == before.id }) {
                p.clips[i] = left; p.clips.insert(right, at: i + 1)
            }
            p.nextId += 1
        case .removeClip(let c, let i): if i < p.clips.count, p.clips[i].id == c.id { p.clips.remove(at: i) }
        case .removeText(let t, let i): if i < p.texts.count, p.texts[i].id == t.id { p.texts.remove(at: i) }
        case .addText(let t): p.texts.append(t); p.nextId += 1
        }
    }

    /// 只含受影响的元素，不序列化整份工程（不变量 1）。
    func diff(_ p: Project) -> JSON {
        switch self {
        case .importAsset(let a, let c): return ["added": ["asset": p.json(of: a), "clip": p.json(of: c)]]
        case .split(let b, let l, let r): return ["before": p.json(of: b), "after": [p.json(of: l), p.json(of: r)]]
        case .removeClip(let c, let i): return ["removed": p.json(of: c), "index": .number(Double(i))]
        case .removeText(let t, let i): return ["removed": p.json(of: t), "index": .number(Double(i))]
        case .addText(let t): return ["added": p.json(of: t)]
        }
    }
}

struct CommandError: Error { let message: String; init(_ m: String) { message = m } }

enum Plan { case read(JSON); case change(Change, result: JSON) }

struct CommandSpec {
    let name: String
    let title: String
    let summary: String
    let params: [(name: String, type: String, required: Bool, note: String)]
    let undoable: Bool
    let mutates: Bool
    let plan: (Project, [String: JSON]) throws -> Plan

    /// 参数结构（JSON Schema），工具清单和参数校验都用它。
    var inputSchema: JSON {
        var props: [String: JSON] = [:]
        for p in params { props[p.name] = ["type": .string(p.type), "description": .string(p.note)] }
        return ["type": "object", "properties": .object(props),
                "required": .array(params.filter(\.required).map { .string($0.name) }), "additionalProperties": false]
    }

    func validate(_ args: [String: JSON]) throws {
        for p in params where p.required && args[p.name] == nil { throw CommandError("缺少参数 \(p.name)") }
        for (k, v) in args {
            guard let p = params.first(where: { $0.name == k }) else { throw CommandError("不认识的参数 \(k)") }
            let ok: Bool
            switch p.type {
            case "string": ok = v.string != nil
            case "number": ok = v.number.map { $0.isFinite } ?? false
            case "boolean": ok = v.bool != nil
            default: ok = false
            }
            if !ok { throw CommandError("参数 \(k) 应为 \(p.type)") }
        }
    }
}

private let eps = 1e-6

let registry: [CommandSpec] = [
    CommandSpec(
        name: "import_media", title: "导入素材",
        summary: "把一个素材文件放到视频轨 V1 的末尾。只记路径、大小、修改时间，不读文件内容，原片只读。",
        params: [("path", "string", true, "素材的绝对路径"),
                 ("durationSeconds", "number", false, "素材时长（秒），可不填；不填时这一段按「到素材结尾」处理")],
        undoable: true, mutates: true,
        plan: { p, a in
            let path = a["path"]!.string!
            guard path.hasPrefix("/") else { throw CommandError("路径要写绝对路径：\(path)") }
            var st = stat()
            guard stat(path, &st) == 0 else { throw CommandError("找不到文件：\(path)") }
            guard (st.st_mode & S_IFMT) == S_IFREG else { throw CommandError("不是普通文件：\(path)") }
            let dur = a["durationSeconds"]?.number
            if let d = dur, d <= 0 { throw CommandError("durationSeconds 要大于 0") }
            guard let start = p.videoEnd else { throw CommandError("视频轨上已有时长未知的一段，接在后面要先知道它的时长") }
            let asset = Asset(id: p.peekId("a"), path: path, size: Int64(st.st_size),
                              mtime: Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9, duration: dur)
            let clip = Clip(id: p.peekId("c", 1), assetId: asset.id, start: start, sourceIn: 0, sourceOut: dur)
            return .change(.importAsset(asset, clip), result: ["asset": p.json(of: asset), "clip": p.json(of: clip)])
        }),
    CommandSpec(
        name: "split_clip", title: "分割",
        summary: "在时间线上某一时刻把视频轨的一段切成前后两段。前一段沿用原 id，后一段是新 id。",
        params: [("clipId", "string", true, "要切的那段的 id（见 read_project）"),
                 ("at", "number", true, "切点，时间线上的秒数")],
        undoable: true, mutates: true,
        plan: { p, a in
            let id = a["clipId"]!.string!, at = a["at"]!.number!
            guard let c = p.clips.first(where: { $0.id == id }) else { throw CommandError("视频轨上没有这一段：\(id)") }
            guard at > c.start + eps else { throw CommandError("切点 \(at) 不在这一段里（它从 \(c.start) 开始）") }
            if let e = p.end(of: c), at >= e - eps { throw CommandError("切点 \(at) 不在这一段里（它到 \(e) 结束）") }
            let cut = c.sourceIn + (at - c.start)
            var left = c; left.sourceOut = cut
            let right = Clip(id: p.peekId("c"), assetId: c.assetId, start: at, sourceIn: cut, sourceOut: c.sourceOut)
            return .change(.split(before: c, left: left, right: right),
                           result: ["left": p.json(of: left), "right": p.json(of: right)])
        }),
    CommandSpec(
        name: "delete_clip", title: "删除",
        summary: "删掉一段（视频段或文字都行）。其余各段位置不动。",
        params: [("clipId", "string", true, "要删的那段的 id")],
        undoable: true, mutates: true,
        plan: { p, a in
            let id = a["clipId"]!.string!
            if let i = p.clips.firstIndex(where: { $0.id == id }) {
                return .change(.removeClip(p.clips[i], index: i), result: ["removed": p.json(of: p.clips[i])])
            }
            if let i = p.texts.firstIndex(where: { $0.id == id }) {
                return .change(.removeText(p.texts[i], index: i), result: ["removed": p.json(of: p.texts[i])])
            }
            throw CommandError("工程里没有这一段：\(id)")
        }),
    CommandSpec(
        name: "add_text", title: "加文字",
        summary: "在文字轨 T1 上加一段文字（标题、字幕都用它）。",
        params: [("text", "string", true, "文字内容"),
                 ("start", "number", false, "开始时刻，时间线上的秒数，默认 0"),
                 ("duration", "number", false, "持续秒数，默认 3")],
        undoable: true, mutates: true,
        plan: { p, a in
            let text = a["text"]!.string!
            let start = a["start"]?.number ?? 0, dur = a["duration"]?.number ?? 3
            guard !text.isEmpty else { throw CommandError("文字不能为空") }
            guard start >= 0, dur > 0 else { throw CommandError("start 不能小于 0，duration 要大于 0") }
            let t = TextItem(id: p.peekId("t"), text: text, start: start, duration: dur)
            return .change(.addText(t), result: ["added": p.json(of: t)])
        }),
    CommandSpec(
        name: "read_project", title: "读工程",
        summary: "读出整份工程：轨道、各段的 id 和起止时刻、素材。只读，不进日志。",
        params: [], undoable: false, mutates: false,
        plan: { p, _ in .read(p.snapshot()) }),
]
