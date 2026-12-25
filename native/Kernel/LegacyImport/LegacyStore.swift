// 旧作品导入（K-14）第一步：读旧版（v07，Node 那一版）数据目录的副本。只读这几处：
// - `product/workspace-product.sqlite` 的 entities 表（namespace、type、id、data JSON）：project、work、revision、
//   assetVersion。每个作品只读 head revision 那一行（不变量第 1 条），历史版本不导。
// - `product/l2-assets.sqlite` 的 l2_source_locations：原处引用的素材在哪（blob_hash → real_path）。
// - `c-command.sqlite` 的 c_command_work：转场、变速、调色这些「效果」，只用来记损失清单。每行的 body 是
//   {revision, state, undo, redo}（旧版 contracts/command.mjs 第 28、34 行），效果在 state.effects 里。
// 拷进旧版的素材在 `product/product/blobs/<前两位>/<sha256>`，单独存的文档在 `product/product/documents/` 下。
//
// 库一律只读打开（SQLITE_OPEN_READONLY），而且只开复制出来、核对过的那份（`LegacyCopy`）：原目录里的库连只读也不开，
// 免得 SQLite 在旁边建 -shm。原目录只用来找拷进旧版的素材（blobs），那些文件只读、不动。
import Foundation

/// 旧版的一个作品。
public struct LegacyWork: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    /// 所在工程的名字。
    public var project: String
    /// head revision 的 id。
    public var revision: String

    public init(id: String, name: String, project: String, revision: String) {
        self.id = id
        self.name = name
        self.project = project
        self.revision = revision
    }
}

/// 旧版的一个素材版本（assetVersion）：按旧的 mediaFacts 填的媒体属性，和文件可能在的位置。
public struct LegacySource: Codable, Equatable, Sendable {
    public var version: String
    /// 导入时的文件名。
    public var name: String
    /// video、audio、image。
    public var kind: String
    public var blobHash: String
    public var bytes: Int64
    public var media: MediaInfo
    /// 文件可能在的位置，按先后试：拷进旧数据目录的那份，再是原处引用的路径（最近核对过的在前）。
    public var candidates: [String]
    /// 拷进旧数据目录的那份该在的位置（就是 `candidates` 的第一个）；哈希不像 sha256 时是 nil。
    public var blob: String?

    /// 原片找不到时登记用的素材：路径记第一个候选位置，指纹是占位值（`legacy:` 加 sha256），
    /// 以后用 relink_asset 带 force 换上文件。导入前在内存里核对计划也用它。
    public func placeholder(id: String) -> Asset {
        Asset(id: id, path: candidates.first ?? name, bookmark: Data(), size: bytes, modified: 0,
              fingerprint: LegacyImport.placeholderPrefix + blobHash, media: media)
    }
}

public final class LegacyStore {
    /// 旧版数据目录的副本：下面是 `product/workspace-product.sqlite`。
    public let directory: String
    /// 原来的旧版数据目录：只用来拼 blobs 下素材的路径。
    public let originals: String
    private let db: Connection
    private var locations: Connection??
    private var commands: Connection??
    private let namespace = "product"

    /// `directory` 是副本，`originals` 是原来的数据目录（不给就当和副本是同一个，测试和看清单时用）。
    public init(directory: String, originals: String? = nil) throws {
        self.directory = directory
        self.originals = originals ?? directory
        let path = directory + "/product/workspace-product.sqlite"
        guard FileManager.default.fileExists(atPath: path) else {
            throw KernelError.invalid("旧版数据目录里没有作品库：\(path)")
        }
        db = try Connection(path: path, readOnly: true)
    }

    /// 没进回收站的工程里的作品，按工程名、作品名排。
    public func works() throws -> [LegacyWork] {
        var projects: [String: [String: Any]?] = [:]
        var out: [LegacyWork] = []
        for w in try entities("work") {
            guard let id = w["id"] as? String, let head = w["headRevisionId"] as? String,
                  w["tombstoneOnly"] as? Bool != true, !Self.trashed(w) else { continue }
            let pid = w["projectId"] as? String ?? ""
            if projects[pid] == nil { projects[pid] = try entity("project", pid) }
            let project = projects[pid] ?? nil
            if let project, Self.trashed(project) { continue }
            out.append(LegacyWork(id: id, name: w["name"] as? String ?? "主片",
                                  project: project?["name"] as? String ?? "", revision: head))
        }
        return out.sorted { ($0.project, $0.name, $0.id) < ($1.project, $1.name, $1.id) }
    }

    /// 作品 head revision 的文档：行里内联的；没有就读单独存的那份。
    public func document(of work: LegacyWork) throws -> [String: Any] {
        guard let r = try entity("revision", work.revision) else {
            throw KernelError.invalid("作品「\(work.name)」的当前版本 \(work.revision) 不在库里")
        }
        if let doc = r["document"] as? [String: Any] { return doc }
        let ref = r["documentRef"] as? String ?? (r["documentRef"] as? [String: Any])?["hash"] as? String
        if let ref, Self.isDigest(ref), let data = FileManager.default.contents(atPath: objectPath(directory, "documents", ref)),
           let doc = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return doc
        }
        throw KernelError.invalid("作品「\(work.name)」的当前版本读不到文档")
    }

    /// 一个素材版本；不在库里时是 nil。
    public func source(_ version: String) throws -> LegacySource? {
        guard let v = try entity("assetVersion", version), let hash = v["blobHash"] as? String else { return nil }
        let kind = v["kind"] as? String ?? "video"
        let blob = Self.isDigest(hash) ? objectPath(originals, "blobs", hash) : nil
        let candidates = (blob.map { [$0] } ?? []) + (try inPlace(hash))
        return LegacySource(version: version, name: v["name"] as? String ?? version, kind: kind, blobHash: hash,
                            bytes: (v["bytes"] as? NSNumber)?.int64Value ?? 0,
                            media: Self.media(v["mediaFacts"] as? [String: Any] ?? [:], kind: kind),
                            candidates: candidates, blob: blob)
    }

    /// 作品上挂的效果，只进损失清单。state.effects 是几张表：{subtitleStyles: {轨道 id: 样式}, audioFades: {片段 id: 淡入淡出},
    /// transitions: {前一个片段 id: {toClipId, kind, durationTicks}}, speeds: {片段 id: {rate, reverse}}, transforms,
    /// colors, envelopes}（旧版 lib/effects/commands.mjs 第 1–2、33 行）。每一项一条：挂在哪、是什么。
    public func effects(of work: String) throws -> [(target: String, what: String)] {
        if commands == nil { commands = try open(directory + "/c-command.sqlite", table: "c_command_work") }
        guard let c = commands ?? nil else { return [] }
        let q = try c.prepare("SELECT json_extract(body, '$.state.effects') FROM c_command_work WHERE work_id = ?1")
        try q.bind(1, work)
        guard try q.step(), !q.isNull(0),
              let maps = try JSONSerialization.jsonObject(with: q.data(0)) as? [String: Any] else { return [] }
        let order = ["subtitleStyles", "audioFades", "transitions", "speeds", "transforms", "colors", "envelopes"]
        var out: [(target: String, what: String)] = []
        for category in order + maps.keys.filter({ !order.contains($0) }).sorted() {
            for (target, value) in (maps[category] as? [String: Any] ?? [:]).sorted(by: { $0.key < $1.key }) {
                out.append((target, Self.effectName(category, value as? [String: Any] ?? [:])))
            }
        }
        return out
    }

    private static func effectName(_ category: String, _ v: [String: Any]) -> String {
        switch category {
        case "subtitleStyles": return "字幕样式"
        case "audioFades": return "声音淡入淡出"
        case "transitions":  // 旧版只有这两种（lib/effects/timing.mjs 第 11 行）
            return "转场（\(["crossfade": "交叉淡化", "black": "黑场"][v["kind"] as? String ?? ""] ?? "其他")）"
        case "speeds":
            let rate = LegacyMapper.format((v["rate"] as? NSNumber)?.doubleValue ?? 1)
            return "变速 ×\(rate)" + (v["reverse"] as? Bool == true ? "、倒放" : "")
        case "transforms": return "效果面板里的画面变换"
        case "colors": return "调色"
        case "envelopes": return "音量包络"
        default: return "效果「\(category)」"
        }
    }

    // MARK: - 读库

    private func entity(_ type: String, _ id: String) throws -> [String: Any]? {
        let q = try db.prepare("SELECT data FROM entities WHERE namespace = ?1 AND type = ?2 AND id = ?3")
        try q.bind(1, namespace)
        try q.bind(2, type)
        try q.bind(3, id)
        guard try q.step() else { return nil }
        return try JSONSerialization.jsonObject(with: q.data(0)) as? [String: Any]
    }

    private func entities(_ type: String) throws -> [[String: Any]] {
        let q = try db.prepare("SELECT data FROM entities WHERE namespace = ?1 AND type = ?2 ORDER BY rowid")
        try q.bind(1, namespace)
        try q.bind(2, type)
        var out: [[String: Any]] = []
        while try q.step() {
            if let d = try JSONSerialization.jsonObject(with: q.data(0)) as? [String: Any] { out.append(d) }
        }
        return out
    }

    private func inPlace(_ hash: String) throws -> [String] {
        if locations == nil { locations = try open(directory + "/product/l2-assets.sqlite", table: "l2_source_locations") }
        guard let c = locations ?? nil else { return [] }
        let q = try c.prepare("SELECT real_path FROM l2_source_locations WHERE blob_hash = ?1 "
                              + "ORDER BY state = 'ok' DESC, verified_at DESC")
        try q.bind(1, hash)
        var out: [String] = []
        while try q.step() { if let p = q.text(0) { out.append(p) } }
        return out
    }

    /// 旁边的库。没有这个文件、或库里没有要读的表时是 nil：旧版没用到原处引用或效果时就没建
    /// （l2-assets.sqlite 先由素材库建出来，原处引用的表要用到时才建）。
    private func open(_ path: String, table: String) throws -> Connection? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        let c = try Connection(path: path, readOnly: true)
        let q = try c.prepare("SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = ?1")
        try q.bind(1, table)
        guard try q.step(), q.int64(0) > 0 else { return nil }
        return c
    }

    private func objectPath(_ root: String, _ category: String, _ hash: String) -> String {
        "\(root)/product/\(namespace)/\(category)/\(hash.prefix(2))/\(hash)"
    }

    private static func isDigest(_ s: String) -> Bool {
        s.utf8.count == 64 && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func trashed(_ record: [String: Any]) -> Bool {
        let trash: Set<String> = ["trash", "trashed", "deleted"]
        return trash.contains(record["status"] as? String ?? "") || trash.contains(record["state"] as? String ?? "")
    }

    /// 旧的 mediaFacts（ffprobe 读的：时长秒数、宽高、帧率、有没有声音）换成 `MediaInfo`。HDR、位深这些旧版没记，
    /// 按 8 位 SDR 填；原片找得到时 K-14b 会重新探测。静态图没有时长，登记成 1 秒（片段长短不受它限制）。
    static func media(_ f: [String: Any], kind: String) -> MediaInfo {
        func num(_ k: String) -> Double { (f[k] as? NSNumber)?.doubleValue ?? 0 }
        let still = kind == "image", picture = kind != "audio"
        let seconds = num("durationSeconds") > 0 ? num("durationSeconds") : num("duration")
        let fps = num("fps")
        var duration = Ticks((seconds * Double(TimeBase.perSecond)).rounded())
        if still, duration <= 0 { duration = TimeBase.perSecond }
        return MediaInfo(duration: duration, width: picture ? Int(num("width")) : 0, height: picture ? Int(num("height")) : 0,
                         frameDuration: picture && !still && fps > 0 ? Ticks((Double(TimeBase.perSecond) / fps).rounded()) : 0,
                         variableFrameRate: false, codec: f["codec"] as? String ?? "", bitDepth: 8, transfer: "",
                         primaries: "", matrix: "", rotation: 0, hasAudio: f["hasAudio"] as? Bool ?? (kind == "audio"),
                         still: still)
    }
}
