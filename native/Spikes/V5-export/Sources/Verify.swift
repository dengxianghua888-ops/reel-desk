// 验证五 · 第 4 项：成片能被系统打开、时长对、音画时长一致。
// 用 AVURLAsset 读（和系统播放器同一套框架），再用 AVAssetReader 把两条轨道从头解到尾，确认能解完。
import AVFoundation

func runVerify(_ args: Args) async throws {
    let url = URL(fileURLWithPath: args.positional[1])
    let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
    var rep = Report()
    rep["test"] = "verify"; rep["file"] = url.lastPathComponent
    let playable = try await asset.load(.isPlayable)
    let dur = try await asset.load(.duration).seconds
    let vts = try await asset.loadTracks(withMediaType: .video)
    let ats = try await asset.loadTracks(withMediaType: .audio)
    rep["playable"] = playable; rep["duration_s"] = r3(dur)
    rep["video_tracks"] = vts.count; rep["audio_tracks"] = ats.count
    if let v = vts.first {
        let r = try await v.load(.timeRange)
        let size = try await v.load(.naturalSize)
        let fds = try await v.load(.formatDescriptions)
        rep["video_s"] = r3(r.duration.seconds); rep["video_size"] = "\(Int(size.width))x\(Int(size.height))"
        rep["video_format_descriptions"] = fds.count
        rep["video_codec"] = fds.map { fourcc(CMFormatDescriptionGetMediaSubType($0)) }
    }
    if let a = ats.first {
        let r = try await a.load(.timeRange)
        rep["audio_s"] = r3(r.duration.seconds)
    }
    if let v = rep["video_s"] as? Double, let a = rep["audio_s"] as? Double { rep["av_diff_ms"] = r3((v - a) * 1000) }
    if let e = args.options["expect"].flatMap(Double.init) { rep["expect_s"] = e; rep["duration_diff_ms"] = r3((dur - e) * 1000) }
    // 两条轨道从头解到尾（视频只解不转换，按 8 位输出），数帧数和音频采样数。
    if args.flag("decode"), let v = vts.first {
        let t = now()
        let rd = try AVAssetReader(asset: asset)
        let vo = AVAssetReaderTrackOutput(track: v, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        vo.alwaysCopiesSampleData = false
        rd.add(vo)
        var ao: AVAssetReaderTrackOutput?
        if let a = ats.first {
            let o = AVAssetReaderTrackOutput(track: a, outputSettings: CutAudioPCMSource.settings)
            o.alwaysCopiesSampleData = false
            rd.add(o); ao = o
        }
        rd.startReading()
        var frames = 0, samples = 0
        let g = DispatchGroup()
        DispatchQueue.global().async(group: g) { while vo.copyNextSampleBuffer() != nil { frames += 1 } }
        if let ao { DispatchQueue.global().async(group: g) { while let sb = ao.copyNextSampleBuffer() { samples += CMSampleBufferGetNumSamples(sb) } } }
        g.wait()
        rep["decode_ok"] = rd.status == .completed
        rep["decoded_frames"] = frames; rep["decoded_audio_samples"] = samples
        rep["decode_s"] = r3(now() - t)
    }
    rep.print()
}

func fourcc(_ c: FourCharCode) -> String {
    String(bytes: [UInt8(c >> 24 & 0xff), UInt8(c >> 16 & 0xff), UInt8(c >> 8 & 0xff), UInt8(c & 0xff)], encoding: .ascii) ?? "?"
}
