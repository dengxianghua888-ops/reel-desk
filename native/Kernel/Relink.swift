// 素材找回和重新关联。
//
// - `AssetCheck`：登记过的素材现在找不找得到、是不是登记时那个文件。界面、Agent、媒体层（AssetLocator）
//   共用这一份判定，别处不再写第二套。碰原片所在的盘（stat、可能读三小段指纹、解书签），只读；同步函数，
//   调用方自己放到合适的队列上。
// - `RelinkAsset`（relink_asset）：给登记过的素材换文件。新文件的大小和三段指纹和登记时一样才换；
//   不一样时要 `force` 为真并写明 `reason`，登记里的身份跟着改。新身份和原因都进日志（参数和差异里）。
//   媒体属性（时长等）不变，所以用到它的片段照样合法。
import Foundation

/// 一个登记过的素材现在的情况。
public enum AssetStatus: Equatable, Sendable {
    /// 登记的路径上就是它。
    case available(path: String)
    /// 登记的路径上没有或换了，书签在别处找到了它（挪了位置或改了名）。能用，可以 relink_asset 改登记。
    case moved(path: String)
    /// 找到了文件，但不是登记的那个（大小或修改时间变了，三段指纹也对不上）。
    case changed(path: String, explanation: String)
    /// 登记的路径上没有文件，书签也没找到对的。
    case missing(explanation: String)

    /// 能用的文件在哪；找不回或换了时为 nil。
    public var usablePath: String? {
        switch self {
        case .available(let p), .moved(let p): return p
        case .changed, .missing: return nil
        }
    }

    /// 找不回或换了的原因（中文，一句）；能用时为 nil。
    public var explanation: String? {
        switch self {
        case .available, .moved: return nil
        case .changed(_, let e), .missing(let e): return e
        }
    }
}

public enum AssetCheck {
    public enum Match: Equatable, Sendable { case same, missing, changed }

    /// `path` 上的文件是不是登记的那个素材：大小和修改时间（纳秒）都一样就算；有一样不同再核三段指纹，
    /// 读不出来算没有，读出来对不上算换了。
    public static func match(_ asset: Asset, at path: String) -> Match {
        var st = stat()
        guard !Task.isCancelled, stat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return .missing }
        let modified = Int64(st.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(st.st_mtimespec.tv_nsec)
        if Int64(st.st_size) == asset.size, modified == asset.modified { return .same }
        guard let now = try? FileIdentity.read(path) else { return .missing }
        return now.size == asset.size && now.fingerprint == asset.fingerprint ? .same : .changed
    }

    /// 先看登记的路径；不是它就解书签，书签指到别处、那里是它才算挪了。
    public static func status(_ asset: Asset) -> AssetStatus {
        if asset.packageMissingLabel != nil { return .missing(explanation: "工程包未带原片，请重新关联素材") }
        let here = match(asset, at: asset.path)
        if here == .same { return .available(path: asset.path) }
        var why = [here == .missing ? "登记的路径上没有文件" : "登记的路径上的文件换了（大小或修改时间变了，三段指纹也对不上）"]
        var elsewhere = Match.missing
        if let moved = FileIdentity.resolve(asset.bookmark)?.path, moved != asset.path {
            elsewhere = match(asset, at: moved)
            if elsewhere == .same { return .moved(path: moved) }
            why.append("书签找到的 \(moved) 也对不上")
            if here == .missing, elsewhere == .changed {
                return .changed(path: moved, explanation: why.joined(separator: "，"))
            }
        } else {
            why.append("书签找不回")
        }
        let placeholder = asset.fingerprint.hasPrefix(LegacyImport.placeholderPrefix)  // 旧作品导入时就没找到
        let explanation = placeholder && here == .missing ? LegacyImport.missingReason : why.joined(separator: "，")
        return here == .changed ? .changed(path: asset.path, explanation: explanation) : .missing(explanation: explanation)
    }

    /// 文档里找不回或被换了的素材，按 id 排；挪了位置但找得到的不算。每个素材都碰一次盘。
    public static func problems(in doc: Document) -> [(asset: Asset, status: AssetStatus)] {
        doc.assets.keys.sorted().compactMap { id in
            let asset = doc.assets[id]!
            let status = status(asset)
            return status.usablePath == nil ? (asset, status) : nil
        }
    }
}

/// 给登记过的素材换文件。身份由调用方读文件得到（`init(id:identity:force:reason:)`），不要自己填。
public struct RelinkAsset: EditCommand {
    public static let name = "relink_asset"
    public static let action = "重新关联素材"
    public static let summary = "给登记过的素材换文件（原片挪了、换了盘）：新文件的大小和三段指纹要和登记时一样；"
        + "不一样时要 force 为真并写明 reason，登记里的身份跟着改"
    public static var paramsSchema: String {
        Schema.text(Schema.object([
            "id": Schema.string("要换文件的素材 id"),
            "path": Schema.string("新文件路径"),
            "bookmark": Schema.string("新文件的系统书签，base64；做不出时为空串", minLength: 0),
            "size": Schema.integer("新文件字节数", minimum: 0),
            "modified": Schema.integer("新文件修改时间，Unix 纳秒"),
            "fingerprint": Schema.string("新文件的抽样指纹"),
            "force": Schema.boolean("大小或指纹和登记时不一样也要换"),
            "reason": Schema.string("force 时写明为什么换"),
        ], required: ["id", "path", "bookmark", "size", "modified", "fingerprint"]))
    }

    public var id: String
    public var path: String
    public var bookmark: Data
    public var size: Int64
    public var modified: Int64
    public var fingerprint: String
    public var force: Bool?
    public var reason: String?

    public init(id: String, identity: FileIdentity, force: Bool = false, reason: String? = nil) {
        self.init(id: id, path: identity.path, bookmark: identity.bookmark, size: identity.size,
                  modified: identity.modified, fingerprint: identity.fingerprint, force: force, reason: reason)
    }

    public init(id: String, path: String, bookmark: Data, size: Int64, modified: Int64, fingerprint: String,
                force: Bool = false, reason: String? = nil) {
        self.id = id
        self.path = path
        self.bookmark = bookmark
        self.size = size
        self.modified = modified
        self.fingerprint = fingerprint
        self.force = force ? true : nil
        self.reason = reason
    }

    public func apply(to doc: inout Document) throws -> Diff {
        guard let old = doc.assets[id] else { throw KernelError.invalid("素材 \(id) 没登记") }
        if size != old.size || fingerprint != old.fingerprint {
            guard force == true else {
                throw KernelError.invalid("\(path) 和登记时的素材 \(id) 不是同一个文件（大小 \(size)，登记时 \(old.size)；"
                                          + "三段指纹\(fingerprint == old.fingerprint ? "一样" : "不一样")）。确认要换，带上 "
                                          + "force: true 和 reason")
            }
            guard reason.map({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) == true else {
                throw KernelError.invalid("force 换文件要写明 reason")
            }
        }
        var new = old
        new.path = path
        new.bookmark = bookmark
        new.size = size
        new.modified = modified
        new.fingerprint = fingerprint
        guard new != old else { throw KernelError.invalid("素材 \(id) 登记的已经是这个文件") }
        let diff = Diff(relinked: [Relink(old: old, new: new)])
        try doc.apply(diff)
        return diff
    }
}

extension Diff {
    /// 登记、去掉、换了文件的素材 id（含成组的各步）。
    var registeredIDs: [String] {
        group.flatMap(\.registeredIDs) + (addedAssets + removedAssets).map(\.id) + relinked.map(\.new.id)
    }

    /// 拿走、放上的片段用到的素材 id，套的 LUT 也算（含成组的各步；标题没有素材）。
    var clipAssets: Set<String> {
        var ids = Set(group.flatMap(\.clipAssets))
        for p in removed + added { p.clip.forEachAsset { ids.insert($0) } }
        return ids
    }
}

/// 差异里的一次换文件：素材 id 不变，身份从 `old` 换成 `new`（clip-v4）。
public struct Relink: Codable, Equatable, Sendable {
    public var old: Asset
    public var new: Asset

    public init(old: Asset, new: Asset) {
        self.old = old
        self.new = new
    }

    enum CodingKeys: String, CodingKey { case old = "o", new = "n" }

    var inverted: Relink { Relink(old: new, new: old) }
}
