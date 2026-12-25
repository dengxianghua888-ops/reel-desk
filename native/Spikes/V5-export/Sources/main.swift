// 验证五 · 导出。用法见 run.sh。
//   v5export index <源片>                         关键帧间隔、帧数、有没有 B 帧
//   v5export cut <源片> [--sink file|null] [--audio aac|copy|none] [--ranges a-b,c-d] [--out 文件]
//   v5export segments <源片> --cache 目录 --out 文件 [--build] [--audio aac|copy] ...
//   v5export transcode <源片> --codec h264|hevc [--mode writer|vt|vt2|decode] [--seconds 60] [--out 文件]
//   v5export verify <成片> [--expect 秒]
// 命令行程序里不用 Task{} 加信号量等主线程（会死锁）：Task.detached 加 RunLoop.main.run()，结束 exit(0)。
import AVFoundation

let args = Args(Array(CommandLine.arguments.dropFirst()))
guard let cmd = args.positional.first, args.positional.count >= 2 else { fail("用法见 main.swift 开头") }

Task.detached {
    do {
        switch cmd {
        case "index": try await runIndex(args)
        case "cut": try await runCut(args)
        case "segments": try await runSegments(args)
        case "transcode": try await runTranscode(args)
        case "verify": try await runVerify(args)
        case "audioprobe": try await runAudioProbe(args)
        case "audiotruth": try await runAudioTruth(args)
        default: fail("不认识的子命令 \(cmd)")
        }
    } catch {
        fail("出错：\(error)")
    }
    exit(0)
}
RunLoop.main.run()

func runIndex(_ args: Args) async throws {
    let asset = AVURLAsset(url: URL(fileURLWithPath: args.positional[1]))
    let vt = try await asset.loadTracks(withMediaType: .video)[0]
    let t = now()
    let idx = try await SampleIndex.load(vt)
    let ms = (now() - t) * 1000
    let syncs = idx.frames.enumerated().filter { $0.element.sync }.map { $0.element.pts.seconds }
    var gaps: [Double] = []
    for i in 1..<syncs.count { gaps.append(syncs[i] - syncs[i - 1]) }
    var rep = Report()
    rep["test"] = "index"; rep["frames"] = idx.frames.count; rep["sync_frames"] = syncs.count
    rep["reordered"] = idx.reordered; rep["index_ms"] = r3(ms)
    rep["gop_s_min"] = r3(gaps.min() ?? 0); rep["gop_s_max"] = r3(gaps.max() ?? 0)
    rep["gop_s_avg"] = r3(gaps.isEmpty ? 0 : gaps.reduce(0, +) / Double(gaps.count))
    rep["first_syncs"] = syncs.prefix(5).map(r3)
    if let t = args.options["probe"].flatMap(Double.init) {
        // 对照：索引里 t 附近的帧，直通读出口和解码读出口从 t 开始吐的前几帧。
        let segs = try await vt.load(.segments).map { "\($0.isEmpty ? "空" : "")\(r3($0.timeMapping.source.start.seconds))→\(r3($0.timeMapping.target.start.seconds))+\(r3($0.timeMapping.target.duration.seconds))" }
        let i = idx.frameCovering(cmt(t))
        rep["segments"] = segs
        rep["index_near"] = (max(0, i - 2)...min(idx.frames.count - 1, i + 3)).map { "\(r3(idx.frames[$0].pts.seconds))\(idx.frames[$0].sync ? "K" : "")" }
        let r = CMTimeRange(start: cmt(t), duration: cmt(1))
        let (_, po) = try makePassReader(asset: asset, track: vt, range: r)
        rep["pass_first"] = (0..<4).compactMap { _ in po.copyNextSampleBuffer() }.map { "\(r3(CMSampleBufferGetPresentationTimeStamp($0).seconds))\(isSync($0) ? "K" : "")" }
        let (_, dout) = try makeDecodeReader(asset: asset, track: vt, range: r, tenBit: true)
        rep["decode_first"] = (0..<4).compactMap { _ in dout.copyNextSampleBuffer() }.map { r3(CMSampleBufferGetPresentationTimeStamp($0).seconds) }
    }
    rep.print()
}

/// 排查用：解码读出口在 [a,b) 上吐了多少采样、首尾时间、中间有没有断档。
func runAudioProbe(_ args: Args) async throws {
    let asset = AVURLAsset(url: URL(fileURLWithPath: args.positional[1]), options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
    let at = try await asset.loadTracks(withMediaType: .audio)[0]
    let r = parseRanges(args.str("range", "0.37-120.035"))[0]
    let rd = try AVAssetReader(asset: asset)
    rd.timeRange = CMTimeRange(start: cmt(r.0), end: cmt(r.1))
    let o = AVAssetReaderTrackOutput(track: at, outputSettings: CutAudioPCMSource.settings)
    rd.add(o); rd.startReading()
    var total = 0, buffers = 0, gaps: [String] = []
    var first = -1.0, lastEnd = -1.0
    while let sb = o.copyNextSampleBuffer() {
        let n = CMSampleBufferGetNumSamples(sb)
        let p = CMSampleBufferGetPresentationTimeStamp(sb).seconds
        if first < 0 { first = p }
        if lastEnd >= 0, abs(p - lastEnd) > 0.5 / 48000, gaps.count < 10 { gaps.append("\(r3(lastEnd))→\(r3(p)) (\(Int(((p - lastEnd) * 48000).rounded())))") }
        lastEnd = p + Double(n) / 48000
        total += n; buffers += 1
    }
    var rep = Report()
    rep["test"] = "audioprobe"; rep["range"] = [r.0, r.1]; rep["want"] = Int(((r.1 - r.0) * 48000).rounded())
    rep["got"] = total; rep["buffers"] = buffers; rep["first_pts"] = first; rep["last_end"] = lastEnd; rep["gaps"] = gaps
    rep["status"] = rd.status.rawValue
    rep.print()
}

/// 排查用：同一时刻 T 的 PCM，读出口 timeRange 从 0 起（当真值）、从 T−0.2 起、从 T 起，三种按时间戳取出来比。
/// 报每种的首个缓冲（时间、采样数），以及和真值在 ±2048 采样里的最佳偏移和偏移 0 时的最大误差。
func runAudioTruth(_ args: Args) async throws {
    let asset = AVURLAsset(url: URL(fileURLWithPath: args.positional[1]), options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
    let at = try await asset.loadTracks(withMediaType: .audio)[0]
    let t = args.num("at", 180.462), rate = 48000.0, win = 4800, pad = 2048
    func grab(_ start: Double) -> (Double, Int, [Float]) {
        let rd = try! AVAssetReader(asset: asset)
        rd.timeRange = CMTimeRange(start: cmt(start), end: cmt(t + 0.5))
        let o = AVAssetReaderTrackOutput(track: at, outputSettings: CutAudioPCMSource.settings)
        rd.add(o); rd.startReading()
        var out = [Float](repeating: .nan, count: win + 2 * pad)
        var first = -1.0, firstN = 0
        while let sb = o.copyNextSampleBuffer() {
            let n = CMSampleBufferGetNumSamples(sb)
            if n == 0 { continue }
            let p = CMSampleBufferGetPresentationTimeStamp(sb).seconds
            if first < 0 { first = p; firstN = n }
            var buf = [Float](repeating: 0, count: n)
            _ = buf.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(CMSampleBufferGetDataBuffer(sb)!, atOffset: 0, dataLength: n * 4, destination: $0.baseAddress!) }
            let base = Int(((p - t) * rate).rounded()) + pad   // 这块缓冲第 0 个采样落在 out 的哪
            for i in 0..<n where base + i >= 0 && base + i < out.count { out[base + i] = buf[i] }
        }
        return (first, firstN, out)
    }
    let (_, _, ref) = grab(0)
    var rep = Report(); rep["test"] = "audiotruth"; rep["at"] = t
    for (name, start) in [("from_minus_0.2", t - 0.2), ("from_t", t)] {
        let (first, firstN, got) = grab(start)
        func err(_ off: Int) -> Float {
            var m: Float = 0
            for i in pad..<(pad + win) where !got[i].isNaN && !ref[i + off].isNaN { m = max(m, abs(got[i] - ref[i + off])) }
            return m
        }
        let best = (-pad + 1..<pad).min { err($0) < err($1) }!
        rep[name] = ["first_pts": first, "first_n": firstN, "max_err_at_0": Double(err(0)), "best_offset": best, "max_err_at_best": Double(err(best)),
                     "nan_in_window": got[pad..<(pad + win)].filter { $0.isNaN }.count]
    }
    rep.print()
}
