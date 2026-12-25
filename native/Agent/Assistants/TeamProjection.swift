import Foundation
import Kernel

public enum TeamSelection: Sendable {
    case clips([String])
    case window(Range<Ticks>)
}

/// Values sent to the model are numbers and aliases. Project IDs, text, asset records and errors stay local.
struct TeamProjection: Sendable {
    static let edits: Set<String> = ["trim_clip", "move_clip", "delete_clip", "split_clip", "set_canvas"]
    let endpoint: any ComparisonEndpoint
    let base: (document: Document, seq: Int64, basis: String)
    let window: Range<Ticks>?
    let ids: [String]
    let tracks: [String]
    let toolList: [ModelTool]

    init(_ endpoint: any ComparisonEndpoint, _ base: (document: Document, seq: Int64, basis: String),
         _ selection: TeamSelection, _ definition: AssistantDefinition) {
        self.endpoint = endpoint
        self.base = base
        switch selection {
        case .clips(let selected):
            window = nil
            var seen = Set<String>()
            ids = selected.prefix(Team.maxClips).filter { seen.insert($0).inserted && base.document.clip($0) != nil }
        case .window(let range):
            let from = max(0, range.lowerBound)
            let bounded = from..<max(from, min(range.upperBound, from + min(Team.maxWindow, Int64.max - from)))
            window = bounded
            var found: [String] = []
            for track in base.document.tracks.prefix(Team.maxTracks) where found.count < Team.maxClips && !bounded.isEmpty {
                var lo = 0, hi = track.clips.count
                while lo < hi {
                    let mid = (lo + hi) / 2
                    if track.clips[mid].end <= from { lo = mid + 1 } else { hi = mid }
                }
                while lo < track.clips.count, track.clips[lo].start < bounded.upperBound, found.count < Team.maxClips {
                    found.append(track.clips[lo].id)
                    lo += 1
                }
            }
            ids = found
        }
        var seen = Set<String>()
        tracks = ids.compactMap { base.document.clip($0)?.track }.filter { seen.insert($0).inserted }
        let allowed = Set(definition.tools)
        let read = ModelTool(name: "read_project", description: "读取选区时间线结构；clip 可填片段别名，只读该片段。",
                             inputSchema: BuiltinTool.schema(["clip": ["type": "string"]]))
        toolList = (allowed.contains(read.name) ? [read] : []) + endpoint.commands.compactMap { c in
            guard Self.edits.contains(c.name), allowed.contains(c.name), let schema = try? JSONValue.parse(c.paramsSchema)
            else { return nil }
            if c.name == "move_clip" {
                return ModelTool(name: c.name, description: "在原轨移动选区片段。",
                                 inputSchema: BuiltinTool.schema(["clip": ["type": "string"], "start": ["type": "integer"]],
                                                                 required: ["clip", "start"]))
            }
            return ModelTool(name: c.name, description: c.summary, inputSchema: schema)
        }
    }

    enum Stale: Error { case baseline }

    func difference(_ doc: Document, actor: String) -> [Placed?] {
        let original = ids.map { doc.clip($0).map { Placed(track: $0.track, clip: $0.clip) } }
        let added = ((ids.count + 1)..<(Team.maxClips + 1)).compactMap { n -> Placed? in
            guard let (track, clip) = doc.clip("\(actor)/c\(n)") else { return nil }
            var normalized = clip
            normalized.id = ""
            return Placed(track: track, clip: normalized)
        }.sorted { ($0.track, $0.clip.start) < ($1.track, $1.clip.start) }
        return original + added.map(Optional.some)
    }

    func call(_ name: String, input: JSONValue, key: String, actor: String) async throws -> ToolResult {
        let unavailable = ToolResult.failure("工具或参数不在三版模式的范围内。")
        guard toolList.contains(where: { $0.name == name }), !key.isEmpty else { return unavailable }
        let requestKey = "\(actor)/\(key)"
        if name != "read_project" {
            do {
                if let prior = try await endpoint.toolReplay(actor: actor, key: requestKey, tool: name, arguments: input.text) {
                    return Self.receipt(prior)
                }
            } catch { return unavailable }
        }
        let draft: DraftView?
        if let id = await endpoint.openDraft(of: actor) { draft = try await endpoint.draft(id) }
        else { draft = nil }
        if let draft, draft.baseline != base.seq || draft.document == nil { throw Stale.baseline }
        let doc = draft?.document ?? base.document
        func resolve(_ n: Int) -> (String, String, String, Clip)? {
            guard (1...Team.maxClips).contains(n) else { return nil }
            let alias = "c\(n)"
            let id = n <= ids.count ? ids[n - 1] : "\(actor)/\(alias)"
            return doc.clip(id).map { (alias, id, $0.track, $0.clip) }
        }
        let target = input["clip"]?.stringValue.flatMap { id in
            Int(id.dropFirst()).flatMap(resolve).flatMap { $0.0 == id ? $0 : nil }
        }
        if name == "read_project" {
            guard input["clip"] == nil || target != nil else { return unavailable }
            let rows = (target.map { [$0] } ?? (1...Team.maxClips).compactMap(resolve)).map { alias, _, track, clip -> JSONValue in
                let trackNumber = tracks.firstIndex(of: track) ?? 0
                return ["id": .string(alias), "track": .string("t\(trackNumber + 1)"), "start": .int(clip.start),
                        "end": .int(clip.end), "in": .int(clip.sourceIn), "out": .int(clip.sourceOut),
                        "title": .bool(clip.title != nil)]
            }
            let canvas = doc.canvas.map { JSONValue.object(["width": .int(Int64($0.width)), "height": .int(Int64($0.height))]) }
            return Self.bounded(["clips": .array(rows), "canvas": canvas ?? .null, "timeBase": .int(TimeBase.perSecond)])
        }
        guard var args = input.objectValue else { return unavailable }
        args["request_key"] = nil
        if name != "set_canvas" {
            guard let (_, id, track, clip) = target, args["ripple"] != .bool(true) else { return unavailable }
            args["clip"] = .string(id)
            switch name {
            case "move_clip":
                guard let start = args["start"]?.intValue, start >= 0, start <= Int64.max - clip.duration, start != clip.start,
                      window.map({ start >= $0.lowerBound && start + clip.duration <= $0.upperBound }) ?? true
                else { return unavailable }
                args["track"] = .string(track)
            case "trim_clip":
                guard let by = args["by"]?.intValue, -clip.duration < by, by < clip.duration,
                      (args["edge"] == "in" && by > 0) || (args["edge"] == "out" && by < 0)
                else { return unavailable }
            case "split_clip":
                guard let at = args["at"]?.intValue, window?.contains(at) ?? true,
                      let alias = args["newID"]?.stringValue, let n = Int(alias.dropFirst()), alias == "c\(n)",
                      n > ids.count, n <= Team.maxClips else { return unavailable }
                args["newID"] = .string("\(actor)/\(alias)")
            default: break
            }
        }
        let params = JSONValue.object(args)
        let request = ToolRequest(key: requestKey, tool: name, arguments: input.text)
        try Task.checkCancellation()
        let receipt: DraftReceipt?
        do {
            receipt = try await endpoint.performInDraft([(name, params.data)], actor: actor,
                                                        basis: draft?.basis ?? base.basis, request: request)
        } catch { return .failure("草稿命令未完成。请检查片段、时间及参数。") }
        guard let receipt else { throw Stale.baseline }
        return Self.receipt(receipt)
    }

    private static func receipt(_ r: DraftReceipt) -> ToolResult {
        bounded(["steps": .int(Int64(r.steps)), "duplicate": .bool(r.duplicate)])
    }

    private static func bounded(_ json: JSONValue) -> ToolResult {
        json.data.count <= Team.maxToolResultBytes ? .ok(json) : .failure("结构结果达到字节上限。")
    }
}
