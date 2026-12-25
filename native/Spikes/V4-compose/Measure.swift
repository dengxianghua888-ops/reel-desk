// V4 验证 · 预览帧率（AVPlayer 正常速度播放）和不限速吞吐（AVAssetReader 拉帧）。
import AVFoundation
import QuartzCore

// 代替屏幕刷新：每毫秒问一次输出有没有该上屏的新帧，有就取走（AVPlayerItemVideoOutput
// 正是自绘预览视图的取帧方式）。capture 回调用于一致性测量在指定帧上截图。
final class Puller: @unchecked Sendable {
    let output: AVPlayerItemVideoOutput
    var capture: ((CVPixelBuffer, CMTime) -> Void)?
    private let lock = NSLock()
    private var running = true
    private var pulls: [(host: Double, item: Double)] = []
    private let done = DispatchSemaphore(value: 0)

    init(_ output: AVPlayerItemVideoOutput) { self.output = output }

    func start() {
        Thread.detachNewThread { [self] in
            Thread.current.qualityOfService = .userInteractive
            while true {
                lock.lock(); let go = running; lock.unlock()
                if !go { break }
                autoreleasepool {
                    let now = CACurrentMediaTime()
                    let it = output.itemTime(forHostTime: now)
                    if output.hasNewPixelBuffer(forItemTime: it) {
                        var disp = CMTime.invalid
                        if let pb = output.copyPixelBuffer(forItemTime: it, itemTimeForDisplay: &disp) {
                            lock.lock(); pulls.append((now, disp.seconds)); lock.unlock()
                            capture?(pb, disp)
                        }
                    }
                }
                usleep(1000)
            }
            done.signal()
        }
    }

    func stop() -> [(host: Double, item: Double)] {
        lock.lock(); running = false; lock.unlock()
        done.wait()
        lock.lock(); defer { lock.unlock() }
        return pulls
    }

    func count() -> Int { lock.lock(); defer { lock.unlock() }; return pulls.count }
    func host(_ n: Int) -> Double? { lock.lock(); defer { lock.unlock() }; return n < pulls.count ? pulls[n].host : nil }
}

// 播放器在主线程上建和操作，和应用里一样
@MainActor
func makePlayer(_ asset: AVAsset, _ vc: AVVideoComposition?, from start: CMTime) async throws -> (AVPlayer, AVPlayerItem, AVPlayerItemVideoOutput) {
    let item = AVPlayerItem(asset: asset)
    item.videoComposition = vc
    let out = AVPlayerItemVideoOutput(pixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
    ])
    item.add(out)
    let player = AVPlayer(playerItem: item)
    player.isMuted = true
    let t0 = CACurrentMediaTime()
    while item.status != .readyToPlay {
        if item.status == .failed { throw item.error ?? NSError(domain: "V4", code: 3) }
        if CACurrentMediaTime() - t0 > 10 { throw NSError(domain: "V4", code: 4, userInfo: [NSLocalizedDescriptionKey: "播放器 10 秒没就绪"]) }
        try await Task.sleep(nanoseconds: 5_000_000)
    }
    if start != .zero { await player.seek(to: start, toleranceBefore: .zero, toleranceAfter: .zero) }
    return (player, item, out)
}

// 预览：正常速度播 seconds 秒（墙钟，从第一帧上屏起算），统计合成器交付和取走的帧
func preview(_ spec: Spec, seconds: Double) async throws -> [String: Any] {
    let (comp, vc) = try await buildComposition(spec)
    let (player, item, out) = spec.plain
        ? try await makePlayer(AVURLAsset(url: spec.src), nil, from: CMTime(seconds: spec.mainStart, preferredTimescale: 600))
        : try await makePlayer(comp, vc, from: .zero)
    let memBefore = footprintMB()
    Stats.shared.reset()
    let mem = MemSampler(); mem.start()
    let cpu0 = cpuSeconds()
    let puller = Puller(out); puller.start()
    let tPlay = CACurrentMediaTime()
    await MainActor.run { player.play() }
    // 窗口从第二帧起算：第一帧可能是起播前定位出来的静帧
    while puller.count() < 2 {
        if CACurrentMediaTime() - tPlay > 10 { throw NSError(domain: "V4", code: 5, userInfo: [NSLocalizedDescriptionKey: "10 秒没开始播"]) }
        try await Task.sleep(nanoseconds: 1_000_000)
    }
    let tFirst = puller.host(1)!
    try await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
    let tEnd = CACurrentMediaTime()
    let cpuPct = (cpuSeconds() - cpu0) / (tEnd - tPlay) * 100
    let status = await MainActor.run { "\(player.timeControlStatus.rawValue) \(player.reasonForWaitingToPlay?.rawValue ?? "-") rate=\(player.rate) t=\(r2(player.currentTime().seconds))" }
    await MainActor.run { player.pause() }
    let pulls = puller.stop()
    let memPeak = mem.stop()
    let snap = Stats.shared.snapshot()
    let window = tEnd - tFirst
    let fps = Double(spec.fps)

    // 合成器一侧：窗口内交付的帧
    let inWin = snap.records.filter { $0.end >= tFirst && $0.end <= tEnd }
    let uniqueCT = Set(inWin.map { Int(($0.ct * fps).rounded()) })
    // 输出一侧（等于上屏）：窗口内取走的帧、相邻两帧之间漏掉的帧
    let shown = pulls.filter { $0.host >= tFirst && $0.host <= tEnd }
    var gapFrames = 0, longestGap = 0
    for i in 1..<max(shown.count, 1) {
        let g = Int(((shown[i].item - shown[i - 1].item) * fps).rounded()) - 1
        if g > 0 { gapFrames += g; longestGap = max(longestGap, g) }
    }
    let mediaSpan = (shown.last?.item ?? 0) - (shown.first?.item ?? 0)
    let expected = Int((mediaSpan * fps).rounded()) + 1
    let renderMs = inWin.map { ($0.end - $0.start) * 1000 }
    let latencyMs = inWin.map { ($0.end - $0.queued) * 1000 }
    let gpuMs = inWin.map { $0.gpuMs }
    let dropped = await MainActor.run { item.accessLog()?.events.last?.numberOfDroppedVideoFrames ?? -1 }
    _ = player
    return [
        "mode": spec.plain ? "preview-plain" : "preview", "canvas": "\(Int(spec.canvas.width))x\(Int(spec.canvas.height))", "cadence_fps": spec.fps,
        "full_blur": spec.fullBlur, "wall_s": r2(window), "media_s": r2(mediaSpan), "playback_speed": r2(mediaSpan / window),
        "compositor_delivered_fps": r2(Double(inWin.count) / window),
        "compositor_unique_frames": uniqueCT.count,
        "shown_fps": r2(Double(shown.count) / window),
        "shown_frames": shown.count, "expected_frames": expected,
        "dropped_frames_gap": gapFrames, "longest_gap_frames": longestGap,
        "player_log_dropped": dropped,
        "cancelled_requests": snap.cancelled, "failed_requests": snap.failed, "max_inflight_requests": snap.maxInflight,
        "render_ms_median": r2(percentile(renderMs, 0.5)), "render_ms_p95": r2(percentile(renderMs, 0.95)),
        "render_ms_max": r2(renderMs.max() ?? .nan),
        "gpu_ms_median": r2(percentile(gpuMs, 0.5)), "gpu_ms_p95": r2(percentile(gpuMs, 0.95)),
        "request_latency_ms_median": r2(percentile(latencyMs, 0.5)), "request_latency_ms_p95": r2(percentile(latencyMs, 0.95)),
        "mem_before_mb": r2(memBefore), "mem_peak_mb": r2(memPeak), "cpu_pct_this_process": r2(cpuPct),
        "ci_memory_limit_mb": V4Compositor.ciMemoryLimitMB,
        "source_frames": snap.source, "player_status_at_end": status,
        "start_latency_ms": r2((tFirst - tPlay) * 1000),
    ]
}

// 不限速吞吐：AVAssetReader 带同一份合成描述尽快拉帧，看合成加两路 4K 解码的上限
func bench(_ spec: Spec) async throws -> [String: Any] {
    let (comp, vc) = try await buildComposition(spec)
    let reader = try AVAssetReader(asset: comp)
    let tracks = try await comp.loadTracks(withMediaType: .video)
    let out = AVAssetReaderVideoCompositionOutput(videoTracks: tracks, videoSettings: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
    ])
    out.videoComposition = vc
    out.alwaysCopiesSampleData = false
    reader.add(out)
    Stats.shared.reset()
    let mem = MemSampler(); mem.start()
    let t0 = CACurrentMediaTime()
    guard reader.startReading() else { throw reader.error ?? NSError(domain: "V4", code: 6) }
    var n = 0
    while autoreleasepool(invoking: { () -> Bool in
        guard let sb = out.copyNextSampleBuffer() else { return false }
        if CMSampleBufferGetImageBuffer(sb) != nil { n += 1 }
        return true
    }) {}
    let wall = CACurrentMediaTime() - t0
    let memPeak = mem.stop()
    if reader.status == .failed { throw reader.error ?? NSError(domain: "V4", code: 7) }
    let snap = Stats.shared.snapshot()
    let renderMs = snap.records.map { ($0.end - $0.start) * 1000 }
    let gpuMs = snap.records.map { $0.gpuMs }
    return [
        "mode": "bench", "canvas": "\(Int(spec.canvas.width))x\(Int(spec.canvas.height))", "cadence_fps": spec.fps,
        "full_blur": spec.fullBlur, "frames": n, "media_s": spec.duration, "wall_s": r2(wall),
        "throughput_fps": r2(Double(n) / wall), "realtime_x": r2(spec.duration / wall),
        "render_ms_median": r2(percentile(renderMs, 0.5)), "render_ms_p95": r2(percentile(renderMs, 0.95)),
        "gpu_ms_median": r2(percentile(gpuMs, 0.5)), "gpu_ms_p95": r2(percentile(gpuMs, 0.95)),
        "mem_peak_mb": r2(memPeak), "source_frames": snap.source, "max_inflight_requests": snap.maxInflight,
    ]
}
