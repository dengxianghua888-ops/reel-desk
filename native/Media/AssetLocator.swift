// 素材 id → 原片文件。先查文档里登记的素材（import_asset）：登记的路径上的文件还是那个文件就用它，
// 不在或换了按文件书签找回；都对不上就报找不回，不拿错的文件去拼。内核只放登记过的素材，没登记的 id 直接报错。
// 「还是那个文件」的判定只在内核一处（`AssetCheck`，Kernel/Relink.swift），这里调它。组装、导出、取画面共用。
import Foundation
import Kernel

struct AssetLocator: Sendable {
    let catalog: SourceCatalog

    func url(_ id: String, in doc: Document) async throws -> URL {
        guard let asset = doc.assets[id] else { throw MediaError.unreadable("素材 \(id) 没登记") }
        let found: Result<URL, MediaError> = await withCheckedContinuation { c in
            MediaProbe.identityQueue.async { c.resume(returning: Self.find(asset)) }
        }
        return try found.get()
    }

    /// 带上登记里的文件身份：relink_asset 换到同一路径上的新文件后，缓存里旧文件打开的那条不再用。
    func source(_ id: String, in doc: Document) async throws -> SourceMedia {
        let found = try await url(id, in: doc)
        let a = doc.assets[id]!  // url(_:in:) 核过登记
        return try await catalog.source(found, version: "\(a.size)-\(a.modified)-\(a.fingerprint)")
    }

    /// 静图片段要画的图（见 StillImage.swift），找回和核对原片的办法和视频一样。这里不解码。
    func still(_ clip: Clip, in doc: Document, canvas: CGSize) async throws -> StillArtwork {
        let found = try await url(clip.asset, in: doc)
        return StillArtwork(clip, doc.assets[clip.asset]!, at: found, canvas: canvas, cache: catalog.stills)
    }

    /// 片段套的 LUT（见 CubeLUT.swift），找回文件的办法和原片一样，找不回同样报错。
    func lut(_ id: String, in doc: Document) async throws -> CubeLUT {
        let found = try await url(id, in: doc)
        let a = doc.assets[id]!
        return try await catalog.lut(found, version: "\(a.size)-\(a.modified)-\(a.fingerprint)")
    }

    /// 素材视频帧的起点表（见 SourceCatalog.frameStarts）。
    func frameStarts(_ id: String, in doc: Document) async throws -> [Ticks]? {
        let found = try await url(id, in: doc)
        let a = doc.assets[id]!
        return try await catalog.frameStarts(found, version: "\(a.size)-\(a.modified)-\(a.fingerprint)")
    }

    /// 同步：stat、可能读指纹、解书签，都碰原片所在的盘。在 identityQueue 上调。
    private static func find(_ asset: Asset) -> Result<URL, MediaError> {
        let status = AssetCheck.status(asset)
        if let path = status.usablePath { return .success(URL(fileURLWithPath: path)) }
        return .failure(.unreadable("素材 \(asset.id) 找不回原片 \(asset.path)：\(status.explanation ?? "对不上")"))
    }
}

extension Clip {
    /// 文字片段（标题）没有素材，不进合成轨道，由 Titles.swift 画。
    var isMedia: Bool { title == nil }
}

extension Track {
    var mediaClips: [Clip] { clips.filter(\.isMedia) }
}
