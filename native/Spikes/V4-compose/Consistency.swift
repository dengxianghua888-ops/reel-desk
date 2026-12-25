// V4 验证 · 预览和导出一致：同一份合成描述，在同样几个时刻
//   (a) 预览路径：AVPlayer 正常播放时从 AVPlayerItemVideoOutput 取到的帧（没取到再退回精确定位取）
//   (b) AVAssetImageGenerator 带同一个 videoComposition 取的帧
//   (c) AVAssetExportSession 导出一段后，从成片里在同样时刻解出的帧
//       HEVC（成片常用，4:2:0 有损）和 ProRes 4444（色度不下采样、近无损，用来把编码损失和管线差异分开）
import AVFoundation
import QuartzCore

final class Captures: @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [Int: (Pixels, CGImage, String)] = [:]
    func put(_ k: Int, _ v: (Pixels, CGImage, String)) { lock.lock(); if frames[k] == nil { frames[k] = v }; lock.unlock() }
    func get(_ k: Int) -> (Pixels, CGImage, String)? { lock.lock(); defer { lock.unlock() }; return frames[k] }
}

func consistency(_ spec: Spec, outDir: URL) async throws -> [String: Any] {
    let (comp, vc) = try await buildComposition(spec)
    let w = Int(spec.canvas.width), h = Int(spec.canvas.height)
    let fps = spec.fps
    // 0.5 秒、1.5 秒在文字关键帧的过渡段里，2.5 秒、3.5 秒在静止段
    let targets = [15, 45, 75, 105].filter { Double($0) / Double(fps) < spec.duration - 0.5 }
    func time(_ k: Int) -> CMTime { CMTime(value: CMTimeValue(k), timescale: fps) }

    // (a) 预览路径
    let (player, _, out) = try await makePlayer(comp, vc, from: .zero)
    let caps = Captures()
    let puller = Puller(out)
    puller.capture = { pb, disp in
        let k = Int((disp.seconds * Double(fps)).rounded())
        guard targets.contains(k), let cg = cgImage(pb) else { return }
        caps.put(k, (pixels(cg, w: w, h: h), cg, "播放中取到"))
    }
    puller.start()
    await MainActor.run { player.play() }
    let playFor = Double(targets.last!) / Double(fps) + 1.0
    try await Task.sleep(nanoseconds: UInt64(playFor * 1e9))
    await MainActor.run { player.pause() }
    _ = puller.stop()
    for k in targets where caps.get(k) == nil {
        await player.seek(to: time(k), toleranceBefore: .zero, toleranceAfter: .zero)
        let t0 = CACurrentMediaTime()
        while !out.hasNewPixelBuffer(forItemTime: time(k)), CACurrentMediaTime() - t0 < 3 {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        var disp = CMTime.invalid
        if let pb = out.copyPixelBuffer(forItemTime: time(k), itemTimeForDisplay: &disp), let cg = cgImage(pb) {
            caps.put(k, (pixels(cg, w: w, h: h), cg, "暂停后精确定位取到 \(r2(disp.seconds))"))
        }
    }

    // (b) 取帧器
    let gen = AVAssetImageGenerator(asset: comp)
    gen.videoComposition = vc
    gen.requestedTimeToleranceBefore = .zero
    gen.requestedTimeToleranceAfter = .zero
    var genFrames: [Int: (Pixels, CGImage, Double)] = [:]
    for k in targets {
        let (cg, actual) = try await gen.image(at: time(k))
        genFrames[k] = (pixels(cg, w: w, h: h), cg, actual.seconds)
    }

    // (c) 导出一段，再从成片里解同样时刻的帧
    var exports: [[String: Any]] = []
    let presets = [("hevc", AVAssetExportPresetHEVCHighestQuality), ("prores4444", AVAssetExportPresetAppleProRes4444LPCM)]
    var hevcFrames: [Int: CGImage] = [:]
    for (name, preset) in presets {
        let url = outDir.appendingPathComponent("export-\(name).mov")
        try? FileManager.default.removeItem(at: url)
        guard let session = AVAssetExportSession(asset: comp, presetName: preset) else { continue }
        session.videoComposition = vc
        session.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: spec.duration, preferredTimescale: 600))
        Stats.shared.reset()
        let t0 = CACurrentMediaTime()
        try await session.export(to: url, as: .mov)
        let wall = CACurrentMediaTime() - t0
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        let eg = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        eg.requestedTimeToleranceBefore = .zero
        eg.requestedTimeToleranceAfter = .zero
        var rows: [[String: Any]] = []
        for k in targets {
            let (cg, actual) = try await eg.image(at: time(k))
            if name == "hevc" { hevcFrames[k] = cg }
            let px = pixels(cg, w: w, h: h)
            var row: [String: Any] = ["frame": k, "t": r2(time(k).seconds), "actual_t": r2(actual.seconds),
                                      "vs_generator": diffJSON(compare(genFrames[k]!.0, px))]
            if let a = caps.get(k) { row["vs_preview"] = diffJSON(compare(a.0, px)) }
            rows.append(row)
        }
        try? FileManager.default.removeItem(at: url)
        let recs = Stats.shared.snapshot().records
        let renderMs = recs.map { ($0.end - $0.start) * 1000 }
        exports.append(["preset": name, "wall_s": r2(wall), "media_s": spec.duration,
                        "realtime_x": r2(spec.duration / wall), "file_mb": r2(Double(size) / 1_048_576),
                        "frames_composed": recs.count, "render_ms_median": r2(percentile(renderMs, 0.5)),
                        "render_ms_p95": r2(percentile(renderMs, 0.95)), "frames": rows])
    }

    // (a) 对 (b)
    var ab: [[String: Any]] = []
    for k in targets {
        guard let a = caps.get(k), let b = genFrames[k] else { ab.append(["frame": k, "missing": true]); continue }
        ab.append(["frame": k, "t": r2(time(k).seconds), "preview_source": a.2, "generator_actual_t": r2(b.2),
                   "diff": diffJSON(compare(a.0, b.0))])
    }

    // 存一组图给人看：第二个时刻的 (a)(b)(c)
    let k = targets[min(1, targets.count - 1)]
    if let a = caps.get(k) { savePNG(a.1, outDir.appendingPathComponent("frame\(k)-a-preview.png")) }
    if let b = genFrames[k] { savePNG(b.1, outDir.appendingPathComponent("frame\(k)-b-generator.png")) }
    if let c = hevcFrames[k] { savePNG(c, outDir.appendingPathComponent("frame\(k)-c-export-hevc.png")) }
    _ = player
    return ["mode": "consistency", "canvas": "\(w)x\(h)", "cadence_fps": fps, "media_s": spec.duration,
            "targets": targets, "preview_vs_generator": ab, "exports": exports,
            "source_frames": Stats.shared.snapshot().source]
}
