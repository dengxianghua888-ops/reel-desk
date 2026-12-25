// 验证五 · 第 2 项：分段渲染缓存加拼接。
// 时间线是源片上连续的一段 [0, T)，切成 N 段，切点故意不落在关键帧上。
// 单数段模拟「加了效果」：解码、在画面左上角压一块白框、硬件重编成 4K HEVC 10 位；
// 双数段没改画面：按第 1 项的办法直通（段头到下一个关键帧重编，其余拷码流）。
// 每段写成一个只有视频的段文件，文件名是内容指纹（源片路径、大小、修改时间、起止、效果、版本）。
// 导出：所有段都命中缓存时，按顺序把段文件直通拷进成片；音频从源片取（aac = 连续重编；copy = 拷 AAC 包）。
// --sink null 时拼接只读不写，量不受盘限制的拼接吞吐；--ref 时只写一个引用段文件的影片头，不拷数据。
import AVFoundation

/// 段边界用帧的原始时间（CMTime），不经过秒数来回换：90000 时基下来回一换可能早一个刻度，解码读出口就会多带进前一帧。
struct SegmentSpec {
    let a: CMTime, b: CMTime, effect: Bool
    var start: Double { a.seconds }
    var end: Double { b.seconds }
}

/// 段边界取在「第 k 等分点 + 0.37 秒」附近，再对齐到覆盖它的那一帧的起点：
/// 编辑器里的切点本来就落在帧上；不对齐的话，跨边界的那一帧会被拆成两半分进两段，帧数多一。
/// 对齐后边界仍然不在关键帧上（关键帧每秒一个）。
func segmentPlan(total: Double, count: Int, idx: SampleIndex) -> [SegmentSpec] {
    var cuts: [CMTime] = [.zero]
    for k in 1..<count {
        let t = (total * Double(k) / Double(count)).rounded(.down) + 0.37
        cuts.append(idx.frames[idx.frameCovering(cmt(t))].pts)
    }
    cuts.append(cmt(total))
    return (0..<count).map { SegmentSpec(a: cuts[$0], b: cuts[$0 + 1], effect: $0 % 2 == 1) }
}

func fnv64(_ s: String) -> String {
    var h: UInt64 = 0xcbf29ce484222325
    for b in s.utf8 { h ^= UInt64(b); h = h &* 0x100000001b3 }
    return String(format: "%016llx", h)
}

func segmentKey(_ src: URL, _ s: SegmentSpec) -> String {
    let attrs = (try? FileManager.default.attributesOfItem(atPath: src.path)) ?? [:]
    let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
    let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
    return fnv64("v1|\(src.path)|\(size)|\(mtime)|\(s.start)|\(s.end)|\(s.effect ? "whitebox" : "none")")
}

/// 模拟效果：左上角 640x360 的亮度压成白色。直接改解码出来的帧。
func whiteBox(_ pb: CVPixelBuffer) {
    CVPixelBufferLockBaseAddress(pb, [])
    defer { CVPixelBufferUnlockBaseAddress(pb, []) }
    guard let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0) else { return }
    let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
    let tenBit = CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
    for y in 0..<min(360, CVPixelBufferGetHeightOfPlane(pb, 0)) {
        let row = base.advanced(by: y * stride)
        if tenBit { row.bindMemory(to: UInt16.self, capacity: 640).update(repeating: 940 << 6, count: 640) }
        else { row.bindMemory(to: UInt8.self, capacity: 640).update(repeating: 235, count: 640) }
    }
}

/// 写一个段文件（只有视频，时间从 0 起）。
func buildSegment(asset: AVAsset, track: AVAssetTrack, idx: SampleIndex, fd: CMFormatDescription, s: SegmentSpec, to url: URL) async throws -> Int {
    let tmp = url.appendingPathExtension("part")
    try? FileManager.default.removeItem(at: tmp)
    let w = try AVAssetWriter(outputURL: tmp, fileType: .mov)
    let vin = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: s.effect ? nil : fd)
    vin.expectsMediaDataInRealTime = false
    w.add(vin); w.startWriting(); w.startSession(atSourceTime: .zero)
    var frames = 0
    let next: () -> CMSampleBuffer?
    if s.effect {
        let dims = CMVideoFormatDescriptionGetDimensions(fd)
        var cfg = EncoderConfig()
        cfg.codec = .hevc; cfg.width = Int(dims.width); cfg.height = Int(dims.height); cfg.tenBit = true
        cfg.bitrate = 30_000_000; cfg.keyInterval = 30; cfg.colorFrom = fd
        let q = BlockingQueue<CMSampleBuffer>(capacity: 16)
        let enc = HWEncoder(cfg) { q.put($0) }
        let start = s.a, end = s.b
        let (reader, out) = try makeDecodeReader(asset: asset, track: track, range: CMTimeRange(start: start, end: end), tenBit: true)
        Thread.detachNewThread {
            while let sb = out.copyNextSampleBuffer() {
                guard let pb = CMSampleBufferGetImageBuffer(sb) else { continue }
                let pts = CMSampleBufferGetPresentationTimeStamp(sb)
                if CMTimeCompare(pts, end) >= 0 { break }
                whiteBox(pb)
                enc.encode(pb, pts: pts - start, duration: CMTimeMinimum(CMSampleBufferGetDuration(sb), end - pts))
            }
            _ = reader
            enc.finish(); q.close()
        }
        next = { q.take() }
    } else {
        let pp = plan(idx, [Piece(a: s.a, b: s.b, offset: .zero)])
        let src = CutVideoSource(asset: asset, track: track, idx: idx, plans: pp, fd: fd, bitrate: 30_000_000)
        next = src.next
    }
    let g = pump(vin, label: "seg", next: { let sb = next(); if sb != nil { frames += 1 }; return sb })
    g.wait()
    await w.finishWriting()
    if w.status != .completed { fail("段文件写失败：\(w.error?.localizedDescription ?? "")") }
    try? FileManager.default.removeItem(at: url)
    try FileManager.default.moveItem(at: tmp, to: url)
    return frames
}

/// 拼接用的视频源：按顺序直通读各段文件，时间戳加上段在时间线上的位置。
final class ConcatSource: @unchecked Sendable {
    let files: [(AVAsset, AVAssetTrack, CMTime)]   // 段文件、它的视频轨、要加的时间（段位置 + 段文件自己的轨道平移）
    private var k = 0
    private var reader: AVAssetReader?
    private var out: AVAssetReaderTrackOutput?
    private(set) var frames = 0
    init(_ files: [(AVAsset, AVAssetTrack, CMTime)]) { self.files = files }
    func next() -> CMSampleBuffer? {
        while k < files.count {
            if out == nil { (reader, out) = try! makePassReader(asset: files[k].0, track: files[k].1, range: nil) }
            while let sb = out!.copyNextSampleBuffer() {
                if CMSampleBufferGetNumSamples(sb) == 0 { continue }
                frames += 1
                return retimed(sb, pts: CMSampleBufferGetPresentationTimeStamp(sb) + files[k].2)
            }
            reader = nil; out = nil; k += 1
        }
        return nil
    }
}

func runSegments(_ args: Args) async throws {
    let src = URL(fileURLWithPath: args.positional[1])
    let cache = URL(fileURLWithPath: args.str("cache", "seg-cache"))
    try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
    let asset = AVURLAsset(url: src, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
    let total = min(args.num("seconds", .infinity), try await asset.load(.duration).seconds)
    let vt = try await asset.loadTracks(withMediaType: .video)[0]
    let at = try await asset.loadTracks(withMediaType: .audio).first
    let vfd = try await formatDescription(vt)
    let idx = try await SampleIndex.load(vt)
    let specs = segmentPlan(total: total, count: args.int("count", 8), idx: idx)
    let urls = specs.map { cache.appendingPathComponent("seg-\(segmentKey(src, $0)).mov") }
    var rep = Report()
    rep["test"] = "segments"; rep["timeline_s"] = r3(total)
    rep["segments"] = specs.map { "\(r3($0.start))-\(r3($0.end))\($0.effect ? " 效果" : " 直通")" }
    rep["boundaries"] = specs.dropFirst().map { r3($0.start) }
    sampler.reset()

    if args.flag("build") {
        // 后台渲段：只渲缓存里没有的段。
        let t = now()
        var built: [[String: Any]] = []
        for (s, u) in zip(specs, urls) where !FileManager.default.fileExists(atPath: u.path) {
            let t1 = now()
            let n = try await buildSegment(asset: asset, track: vt, idx: idx, fd: vfd, s: s, to: u)
            built.append(["seg": "\(r3(s.start))-\(r3(s.end))", "effect": s.effect, "frames": n, "s": r3(now() - t1),
                          "mb": r3(Double(fileSize(u)) / 1048576)])
        }
        rep["build_s"] = r3(now() - t); rep["built"] = built
        rep["build_peak_mb"] = r3(sampler.peak)
        sampler.reset()
    }

    // 按下导出：先查缓存，再拼。
    let t0 = now()
    let missing = urls.filter { !FileManager.default.fileExists(atPath: $0.path) }
    if !missing.isEmpty { fail("还有 \(missing.count) 段没缓存，先 --build") }
    var files: [(AVAsset, AVAssetTrack, CMTime)] = []
    for (s, u) in zip(specs, urls) {
        let a = AVURLAsset(url: u)
        guard let t = try await a.loadTracks(withMediaType: .video).first else { fail("段文件没有视频：\(u.path)") }
        // 直通读出口给媒体时间；段文件首帧不在 0 时写入端会加空编辑，要把这段平移加回来。
        files.append((a, t, s.a + (try await trackShift(t))))
    }
    let outURL = URL(fileURLWithPath: args.str("out", "segments.mov"))
    let audioMode = args.str("audio", "aac")
    let sink = args.flag("ref") ? "ref" : args.str("sink", "file")
    var rate = 48000.0, aShift = CMTime.zero
    var afd: CMFormatDescription?
    if let at {
        afd = try await formatDescription(at)
        rate = CMAudioFormatDescriptionGetStreamBasicDescription(afd!)!.pointee.mSampleRate
        aShift = try await trackShift(at)
    }
    let gaps = at == nil ? [] : try await audioGaps(at!, rate: rate)
    let ps = pieces([(0, total)])
    let audioNext: (() -> CMSampleBuffer?)? = at.map { at in
        audioMode == "copy" ? CutAudioCopySource(asset: asset, track: at, ps: ps, rate: rate, shift: aShift).next
                            : CutAudioPCMSource(asset: asset, track: at, ps: ps, rate: rate, gaps: gaps).next
    }
    let concat = ConcatSource(files)
    var vBytes = 0
    var el = 0.0
    if sink == "ref" {
        // 引用影片：只写影片头，样本数据留在段文件和源片里。不能单独拿走分享。
        try? FileManager.default.removeItem(at: outURL)
        let movie = AVMutableMovie()
        guard let mv = movie.addMutableTrack(withMediaType: .video, copySettingsFrom: nil, options: nil) else { fail("引用影片加不了视频轨") }
        for (a, t, off) in files {
            try mv.insertTimeRange(CMTimeRange(start: .zero, duration: try await a.load(.duration)), of: t, at: off, copySampleData: false)
        }
        if let at {
            guard let mt = movie.addMutableTrack(withMediaType: .audio, copySettingsFrom: at, options: nil) else { fail("引用影片加不了音轨") }
            try mt.insertTimeRange(CMTimeRange(start: .zero, duration: cmt(total)), of: at, at: .zero, copySampleData: false)
        }
        try movie.writeHeader(to: outURL, fileType: .mov, options: .addMovieHeaderToDestination)
        el = now() - t0
    } else if sink == "null" {
        let g = DispatchGroup()
        DispatchQueue.global().async(group: g) { while let sb = concat.next() { vBytes += sampleBytes(sb) } }
        if let audioNext { DispatchQueue.global().async(group: g) { while audioNext() != nil {} } }
        g.wait()
        el = now() - t0
    } else {
        try? FileManager.default.removeItem(at: outURL)
        let w = try AVAssetWriter(outputURL: outURL, fileType: .mov)
        let vin = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: vfd)
        vin.expectsMediaDataInRealTime = false
        w.add(vin)
        var ain: AVAssetWriterInput?
        if audioNext != nil, let afd {
            let i = audioMode == "copy" ? AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: afd) : aacInput(afd)
            i.expectsMediaDataInRealTime = false
            w.add(i); ain = i
        }
        w.startWriting(); w.startSession(atSourceTime: .zero)
        let gv = pump(vin, label: "v", next: concat.next) { vBytes += $0 }
        let ga = ain.map { pump($0, label: "a", next: audioNext!) }
        gv.wait(); ga?.wait()
        await w.finishWriting()
        if w.status != .completed { fail("写成片失败：\(w.error?.localizedDescription ?? "")") }
        el = now() - t0
        rep["fsync_s"] = r3(fullFsync(outURL))
    }
    rep["sink"] = sink; rep["audio"] = audioMode
    rep["export_s"] = r3(el)
    rep["frames"] = concat.frames
    rep["video_mb"] = r3(Double(vBytes) / 1048576)
    if sink != "null" { rep["output_mb"] = r3(Double(fileSize(outURL)) / 1048576) }
    if el > 0 && vBytes > 0 { rep["mb_per_s"] = r3(Double(vBytes) / 1048576 / el) }
    rep["cache_mb"] = r3(Double(urls.map(fileSize).reduce(0, +)) / 1048576)
    rep.print()
}
