import Agent
import Foundation
import Kernel

enum ProjectExchange {
    static let format = "editing-agent/project"
    static let version = 1
    static let maxEntries = 2
    static let maxManifestBytes = 4 * 1024
    static let maxProjectBytes = 8 * 1024 * 1024
    static let maxCommentsBytes = 1024 * 1024
    typealias Hash = @Sendable (Data) -> String

    struct Comment: Codable, Sendable {
        let id: String
        let at: Ticks
        let end: Ticks?
        let text: String

        init(id: String, at: Ticks, end: Ticks?, text: String) {
            self.id = id
            self.at = at
            self.end = end
            self.text = text
        }

        init(_ comment: ReviewComment) {
            self.init(id: comment.id, at: comment.at, end: comment.end, text: comment.observation)
        }
    }

    /// Preflight captures validated contents. Import consumes that value without reopening the selected directory.
    struct Contents: Sendable {
        let title: String
        let snapshot: PortableProjectSnapshot
        let comments: [Comment]

        fileprivate init(project: Project, comments: [Comment]) {
            title = project.title
            snapshot = .init(sourceSeq: project.sourceSeq, state: .init(canvas: project.canvas, tracks: project.tracks, assets: project.assets))
            self.comments = comments
        }
    }

    fileprivate struct Project: Codable {
        var documentVersion = version
        var timeBase = TimeBase.perSecond
        let title: String
        let sourceSeq: Int64
        let canvas: Canvas?
        let tracks: [Track]
        let assets: [PortableProjectAsset]
    }

    private enum Kind: String, Codable {
        case project, comments
        var name: String { rawValue + ".json" }
        var limit: Int { self == .project ? maxProjectBytes : maxCommentsBytes }
    }

    private struct Manifest: Codable {
        var format = ProjectExchange.format
        var version = ProjectExchange.version
        let entries: [Entry]
    }

    private struct Entry: Codable {
        let kind: Kind
        let name: String
        let byteCount: Int
        let sha256: String
    }

    static func write(_ snapshot: PortableProjectSnapshot, title: String, comments: [Comment], keepFilenames: Bool,
                      to url: URL, privacy: PortableText, sha256: Hash) throws {
        let path = try packagePath(url)
        let assets = snapshot.state.assets.sorted { $0.id < $1.id }.enumerated().map { index, asset in
            PortableProjectAsset(id: asset.id, label: keepFilenames ? asset.label : "素材 \(index + 1)",
                                 media: asset.media, byteCount: asset.byteCount, fingerprint: asset.fingerprint)
        }
        let project = Project(title: title, sourceSeq: snapshot.sourceSeq, canvas: snapshot.state.canvas,
                              tracks: snapshot.state.tracks, assets: assets)
        try check(project, comments: comments)
        var files = [(Kind.project, try CanonicalJSON.encode(project))]
        if !comments.isEmpty { files.append((.comments, try CanonicalJSON.encode(comments))) }
        let entries = try files.map { kind, bytes in
            guard bytes.count <= kind.limit else { throw KernelError.invalid("\(kind.name) 超出大小上限") }
            let field = kind == .project ? "" : kind.name
            try privacy.validate(JSONValue.parse(bytes), at: field)
            return Entry(kind: kind, name: kind.name, byteCount: bytes.count, sha256: sha256(bytes))
        }
        let manifest = try CanonicalJSON.encode(Manifest(entries: entries))
        try AtomicFileExport.writeDirectory(to: path) { stage in
            for (kind, bytes) in files { try bytes.write(to: URL(fileURLWithPath: stage + "/" + kind.name)) }
            try manifest.write(to: URL(fileURLWithPath: stage + "/manifest.json"))
            try Task.checkCancellation()
        }
    }

    static func read(_ url: URL, sha256: Hash) throws -> Contents {
        let input = try ProjectPackageInput(path: packagePath(url))
        let manifest = try decode(Manifest.self, input.read("manifest.json", limit: maxManifestBytes), "manifest.json")
        guard manifest.format == format, manifest.version == version else {
            throw KernelError.invalid("不支持的工程包格式或版本")
        }
        let kinds = Set(manifest.entries.map(\.kind))
        guard manifest.entries.count <= maxEntries, manifest.entries.count == kinds.count, kinds.contains(.project) else {
            throw KernelError.invalid("工程包清单条目不合法")
        }
        let declared = Set(kinds.map(\.name) + ["manifest.json"])
        guard try input.names(limit: maxEntries + 1) == declared else { throw KernelError.invalid("工程包目录和清单不一致") }
        var files: [Kind: Data] = [:]
        for entry in manifest.entries {
            guard entry.name == entry.kind.name, (1...entry.kind.limit).contains(entry.byteCount) else {
                throw KernelError.invalid("\(entry.kind.name) 的名称或清单大小不合法")
            }
            let bytes = try input.read(entry.kind.name, limit: entry.byteCount, expected: entry.byteCount)
            guard sha256(bytes) == entry.sha256 else { throw KernelError.invalid("\(entry.kind.name) 的 SHA-256 不符") }
            files[entry.kind] = bytes
        }
        guard try input.names(limit: maxEntries + 1) == declared else { throw KernelError.invalid("读取期间工程包目录发生变化") }
        guard let projectBytes = files[.project] else { throw KernelError.invalid("工程包缺少 project.json") }
        let project = try decode(Project.self, projectBytes, Kind.project.name)
        let comments = try files[.comments].map { try decode([Comment].self, $0, Kind.comments.name) } ?? []
        try check(project, comments: comments)
        return Contents(project: project, comments: comments)
    }

    private static func packagePath(_ url: URL) throws -> String {
        guard url.isFileURL, url.pathExtension.lowercased() == "editingproject", !url.path.utf8.contains(0) else {
            throw KernelError.invalid("请选择本地 .editingproject 目录")
        }
        return url.path
    }

    private static func decode<T: Codable>(_ type: T.Type, _ bytes: Data, _ name: String) throws -> T {
        guard !bytes.contains(0), let text = String(data: bytes, encoding: .utf8) else {
            throw KernelError.invalid("\(name) 必须为 UTF-8 JSON")
        }
        let raw = try PortableJSON.parseUnambiguous(text)
        let decoded = try JSONDecoder().decode(type, from: bytes)
        // Project fields reuse Kernel Codable. The v1 projection has one field shape, including omission of defaults.
        guard try raw == JSONValue.parse(CanonicalJSON.encode(decoded)) else {
            throw KernelError.invalid("\(name) 含未知字段或非规范字段值")
        }
        try PortableText().validate(raw, at: name)
        return decoded
    }

    private static func check(_ project: Project, comments: [Comment]) throws {
        guard project.documentVersion == version, project.timeBase == TimeBase.perSecond, project.sourceSeq >= 0,
              !project.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !project.title.utf8.contains(0) else {
            throw KernelError.invalid("project.json 的版本、时基、序号或标题不合法")
        }
        var media: [String: MediaInfo] = [:]
        for (index, asset) in project.assets.enumerated() {
            let label = asset.label.removingPercentEncoding ?? asset.label
            guard !label.isEmpty, !label.utf8.contains(0), !label.contains("/"), !label.contains("\\") else {
                throw KernelError.invalid("assets[\(index)].label 含路径分隔符或为空")
            }
            guard media.updateValue(asset.media, forKey: asset.id) == nil else { throw KernelError.invalid("素材 ID 重复") }
        }
        var duration: Ticks = 0
        var tracks = Set<String>()
        var clips = Set<String>()
        for track in project.tracks {
            guard tracks.insert(track.id).inserted else { throw KernelError.invalid("轨道 ID 重复") }
            for clip in track.clips {
                guard clips.insert(clip.id).inserted else { throw KernelError.invalid("片段 ID 重复") }
                if clip.title == nil, media[clip.asset] == nil { throw KernelError.invalid("片段 \(clip.id) 引用不存在的素材") }
                if let lut = clip.grade?.lut, media[lut]?.lut == nil { throw KernelError.invalid("片段 \(clip.id) 引用不存在的 LUT") }
                guard clip.sourceIn >= 0, clip.sourceOut > clip.sourceIn, clip.start >= 0,
                      clip.start <= Ticks.max - clip.duration else { throw KernelError.invalid("片段 \(clip.id) 的时间不合法") }
                duration = max(duration, clip.end)
            }
        }
        var ids = Set<String>()
        for (i, comment) in comments.enumerated() {
            guard !comment.id.isEmpty, ids.insert(comment.id).inserted,
                  (0...duration).contains(comment.at), (comment.at...duration).contains(comment.end ?? comment.at) else {
                throw KernelError.invalid("comments.json[\(i)] 的 ID 或时点不合法")
            }
        }
    }
}
