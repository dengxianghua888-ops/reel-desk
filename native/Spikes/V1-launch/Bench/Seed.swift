// 造作品库：200 个作品；最近一个有 4 条轨道、200 个片段的快照，外加 10 条日志尾巴，片段引用 10 分钟 4K 样片。
import AVFoundation
import Foundation
import ImageIO
import UniformTypeIdentifiers

func seedLibrary(db: String, mediaPath: String) async throws {
    for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: db + suffix) }
    let store = try Store(path: db)
    try store.createSchema()

    var st = stat()
    guard stat(mediaPath, &st) == 0 else { throw StoreError(description: "样片不存在：\(mediaPath)") }
    let asset = AVURLAsset(url: URL(fileURLWithPath: mediaPath))
    let duration = try await asset.load(.duration)
    let media = MediaRef(id: 1, path: mediaPath, size: Int64(st.st_size), mtime: Double(st.st_mtimespec.tv_sec),
                         duration: Int64(CMTimeGetSeconds(duration) * Double(ticksPerSecond)))

    let total = 200
    let recentId = Int64(total)
    let now = Date().timeIntervalSince1970
    try store.exec("BEGIN")
    for i in 1...total {
        let recent = i == total
        let n = recent ? 200 : 20 + (i * 37) % 180
        let counts = recent ? [40, 80, 50, 30]
            : [max(n / 5, 1), max(n * 2 / 5, 1), max(n / 4, 1), max(n - n / 5 - n * 2 / 5 - n / 4, 1)]
        var p = makeProject(id: Int64(i), name: recent ? "旅行口播 · 第 3 版" : "作品 \(i)", media: media,
                            clipsPerTrack: counts, seed: UInt64(i))
        try store.saveSnapshot(p, seq: 0)
        if recent, let mi = p.mainTrackIndex {
            // 快照之后的日志尾巴：10 次分割，重开时要重放
            for k in 0..<10 {
                let c = p.tracks[mi].clips[k * 7 + 1]
                let cmd = Command.split(track: p.tracks[mi].id, clip: c.id, at: c.start + c.duration / 2)
                try p.apply(cmd)
                try store.append(project: p.id, seq: Int64(k + 1), actor: "user", command: cmd)
            }
        }
        try store.saveProjectRow(p, updated: now - Double(total - i) * 3600)
    }
    try store.setState("recent", String(recentId))
    try store.exec("COMMIT")

    // 封面帧：播放头处的那一帧，存成 JPEG（给「先显示封面帧」的退路用）
    let (p, _, _) = try store.loadProject(id: recentId)
    guard let mi = p.mainTrackIndex, let ci = p.clipIndex(track: mi, at: p.playhead) else { return }
    let c = p.tracks[mi].clips[ci]
    let srcTime = CMTime(value: c.sourceIn + (p.playhead - c.start), timescale: CMTimeScale(ticksPerSecond))
    let gen = AVAssetImageGenerator(asset: asset)
    gen.requestedTimeToleranceBefore = .zero
    gen.requestedTimeToleranceAfter = .zero
    gen.maximumSize = CGSize(width: 1920, height: 1080)
    let (img, _) = try await gen.image(at: srcTime)
    let data = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return }
    CGImageDestinationAddImage(dest, img, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
    CGImageDestinationFinalize(dest)
    try store.savePoster(project: recentId, playhead: p.playhead, jpeg: data as Data)
    try store.exec("PRAGMA wal_checkpoint(TRUNCATE)")
    print("作品库：\(db)\n  \(total) 个作品；最近一个 \(p.tracks.count) 条轨道、快照 200 个片段 + 日志 10 条 → \(p.clipCount) 个片段，"
        + "时长 \(p.duration / ticksPerSecond) 秒，播放头 \(Double(p.playhead) / Double(ticksPerSecond)) 秒；封面帧 \(data.length / 1024) KB")
}
