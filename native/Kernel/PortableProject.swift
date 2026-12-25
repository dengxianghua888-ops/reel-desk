// 工程包只读已提交的当前编辑结果。清单、文本隐私校验和包编码由互通层处理。
import Foundation

public struct PortableProjectSnapshot: Equatable, Sendable {
    public let sourceSeq: Int64
    public let state: PortableProjectState

    public init(sourceSeq: Int64, state: PortableProjectState) {
        self.sourceSeq = sourceSeq
        self.state = state
    }
}

/// 复用现有画布、轨和片段定义。Codable 供种子命令在内核日志中重放。
public struct PortableProjectState: Codable, Equatable, Sendable {
    public let canvas: Canvas?
    public let tracks: [Track]
    public let assets: [PortableProjectAsset]

    public init(canvas: Canvas?, tracks: [Track], assets: [PortableProjectAsset]) {
        self.canvas = canvas
        self.tracks = tracks
        self.assets = assets
    }

    init(_ document: Document) {
        canvas = document.canvas
        tracks = document.tracks.map { Track(id: $0.id, clips: $0.clips.map { $0 }) }
        assets = document.assetOrder.map { PortableProjectAsset(document.assets[$0]!) }
    }
}

public struct PortableProjectAsset: Codable, Equatable, Sendable {
    public let id: String
    public let label: String
    public let media: MediaInfo
    public let byteCount: Int64
    public let fingerprint: String

    public init(id: String, label: String, media: MediaInfo, byteCount: Int64, fingerprint: String) {
        self.id = id
        self.label = label
        self.media = media
        self.byteCount = byteCount
        self.fingerprint = fingerprint
    }

    init(_ asset: Asset) {
        self.init(id: asset.id, label: asset.packageMissingLabel ?? (asset.path as NSString).lastPathComponent,
                  media: asset.media, byteCount: asset.size, fingerprint: asset.fingerprint)
    }

    var missingAsset: Asset {
        Asset(id: id, path: Asset.packageMissingPrefix + label, bookmark: Data(), size: byteCount,
              modified: 0, fingerprint: fingerprint, media: media)
    }
}

extension Asset {
    /// 保留给工程包的逻辑占位。保留标签供缺片时再次导出，重连照旧替换整个本地文件身份。
    static let packageMissingPrefix = "package-missing:"

    var packageMissingLabel: String? {
        guard path.hasPrefix(Self.packageMissingPrefix), modified == 0, bookmark.isEmpty else { return nil }
        return String(path.dropFirst(Self.packageMissingPrefix.count))
    }
}

/// 只在隐藏暂存工程的首条日志中执行。重放走登记表和同一份差异。
struct RestoreProjectState: EditCommand {
    static let name = "restore_project_state"
    static let action = "载入工程状态"
    static let summary = "在空暂存工程中载入工程包的当前编辑结果"
    static let paramsSchema = Schema.text(Schema.object(["state": ["type": "object"]]))

    let state: PortableProjectState

    func apply(to doc: inout Document) throws -> Diff {
        guard doc == Document() else { throw KernelError.invalid("载入工程状态要求空文档") }
        let setup = Diff(canvas: state.canvas.map { CanvasChange(old: nil, new: $0) },
                         addedAssets: state.assets.map(\.missingAsset))
        let tracks = state.tracks.map { track in
            Diff(addedTrack: track.id, added: track.clips.map { Placed(track: track.id, clip: $0) })
        }
        let diff = Diff(group: [setup] + tracks)
        try doc.apply(diff)
        return diff
    }
}
