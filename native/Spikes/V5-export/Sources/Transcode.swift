// 验证五 · 第 3 项：全量重编码成 1080p，自己管「解码 → 硬件编码 → 写入」管线。
//   decode  只解码（含解码端缩放），量解码器上限
//   writer  AVAssetReader 解码缩放 → AVAssetWriterInput 带压缩设置（编码交给写入端）
//   vt      AVAssetReader 解码缩放 → 自己的 VTCompressionSession（关实时、偏速度）→ 直通写入
//   vt2     时间线劈成两半，两套「解码 + 编码」并行；前半直接进成片，后半先进临时段文件，前半写完再拷进来
// 缩放放在哪（--scale）：
//   reader    读出口设输出宽高，解码端缩放（12-10 第一轮全用这个，实测解码加缩放只有约 240 帧每秒）
//   transfer  原尺寸解码，自己用 VTPixelTransferSession 缩到 1080p 再送编码
//   encoder   原尺寸解码，4K 帧直接送 1080p 的编码会话（或带压缩设置的写入端），由它内部缩放
// 音频：解成 PCM，写入端连续编一次 AAC（和第 1 项 aac 模式一样）。
import AVFoundation
import VideoToolbox

enum ScaleAt: String { case reader, transfer, encoder }

/// 4K → 1080p：VTPixelTransferSession，目标缓冲取自自己的池。
final class Scaler: @unchecked Sendable {
    let session: VTPixelTransferSession
    let pool: CVPixelBufferPool
    init(width: Int, height: Int, tenBit: Bool) {
        var s: VTPixelTransferSession?
        let st = VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &s)
        guard st == noErr, let s else { fail("建缩放会话失败 \(st)") }
        session = s
        let attrs: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey:
                                        tenBit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                      kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
                                      kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any]]
        var p: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &p)
        guard let p else { fail("建缩放缓冲池失败") }
        pool = p
    }
    func scale(_ pb: CVPixelBuffer) -> CVPixelBuffer {
        var dst: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &dst)
        guard let dst else { fail("缩放目标缓冲取不到") }
        CVBufferPropagateAttachments(pb, dst)   // 色彩标签照抄，缩放时不做色彩转换
        let st = VTPixelTransferSessionTransferImage(session, from: pb, to: dst)
        if st != noErr { fail("缩放失败 \(st)") }
        return dst
    }
}

struct TranscodeSpec {
    let codec: Codec
    let bitrate: Int
    var realTime = false
    var speed = true
    var scale = ScaleAt.reader
    var tenBit: Bool { codec == .hevc }   // HEVC 出 Main10 保留 10 位；H.264 出 8 位
    let size = (1920, 1080)
}

/// 一条「解码 → 编码」流水线，编好的样本进有界队列。pts 减去 base 后输出。
final class EncodeLane: @unchecked Sendable {
    let queue = BlockingQueue<CMSampleBuffer>(capacity: 32)
    private(set) var frames = 0
    private var encoder: HWEncoder!

    init(asset: AVAsset, track: AVAssetTrack, range: CMTimeRange, spec: TranscodeSpec, colorFrom: CMFormatDescription, base: CMTime) {
        var cfg = EncoderConfig()
        cfg.codec = spec.codec; cfg.width = spec.size.0; cfg.height = spec.size.1; cfg.tenBit = spec.tenBit
        cfg.bitrate = spec.bitrate; cfg.colorFrom = colorFrom
        cfg.realTime = spec.realTime; cfg.speed = spec.speed; cfg.reorder = false; cfg.keyInterval = 60
        encoder = HWEncoder(cfg) { [queue] sb in queue.put(sb) }
        Thread.detachNewThread { [self] in
            let scaler = spec.scale == .transfer ? Scaler(width: spec.size.0, height: spec.size.1, tenBit: spec.tenBit) : nil
            let (reader, out) = try! makeDecodeReader(asset: asset, track: track, range: range, tenBit: spec.tenBit,
                                                      size: spec.scale == .reader ? spec.size : nil)
            while let sb = out.copyNextSampleBuffer() {
                guard let pb = CMSampleBufferGetImageBuffer(sb) else { continue }
                encoder.encode(scaler?.scale(pb) ?? pb, pts: CMSampleBufferGetPresentationTimeStamp(sb) - base, duration: CMSampleBufferGetDuration(sb))
                frames += 1
            }
            if reader.status == .failed { fail("解码失败：\(reader.error?.localizedDescription ?? "")") }
            encoder.finish()
            queue.close()
        }
    }
}

func writerVideoSettings(_ spec: TranscodeSpec) -> [String: Any] {
    var comp: [String: Any] = [AVVideoAverageBitRateKey: spec.bitrate, AVVideoMaxKeyFrameIntervalKey: 60,
                               AVVideoExpectedSourceFrameRateKey: 30]
    if spec.codec == .hevc { comp[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel as String }
    else { comp[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel; comp[AVVideoAllowFrameReorderingKey] = false }
    return [AVVideoCodecKey: spec.codec == .hevc ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: spec.size.0, AVVideoHeightKey: spec.size.1, AVVideoCompressionPropertiesKey: comp]
}

func aacInput(_ afd: CMFormatDescription) -> AVAssetWriterInput {
    let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(afd)!.pointee
    let i = AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: asbd.mSampleRate,
                                                                   AVNumberOfChannelsKey: asbd.mChannelsPerFrame, AVEncoderBitRateKey: 160_000])
    i.expectsMediaDataInRealTime = false
    return i
}

func runTranscode(_ args: Args) async throws {
    let src = URL(fileURLWithPath: args.positional[1])
    guard let codec = Codec(rawValue: args.str("codec", "hevc")) else { fail("--codec h264|hevc") }
    let mode = args.str("mode", "vt")
    var spec = TranscodeSpec(codec: codec, bitrate: args.int("bitrate", codec == .hevc ? 7_000_000 : 10_000_000))
    spec.realTime = args.int("realtime", 0) == 1
    spec.speed = args.int("speed", 1) == 1
    guard let sc = ScaleAt(rawValue: args.flag("native") ? "encoder" : args.str("scale", "reader")) else { fail("--scale reader|transfer|encoder") }
    spec.scale = sc
    let asset = AVURLAsset(url: src, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
    let total = try await asset.load(.duration).seconds
    let secs = min(args.num("seconds", total), total)
    let range = CMTimeRange(start: .zero, duration: cmt(secs))
    let vt = try await asset.loadTracks(withMediaType: .video)[0]
    let at = try await asset.loadTracks(withMediaType: .audio).first
    let vfd = try await formatDescription(vt)
    let afd = at == nil ? nil : try await formatDescription(at!)
    let outURL = URL(fileURLWithPath: args.str("out", "transcode.mov"))
    var rep = Report()
    rep["test"] = "transcode"; rep["mode"] = mode; rep["codec"] = codec.rawValue; rep["bitrate"] = spec.bitrate
    rep["output_s"] = r3(secs); rep["scale"] = sc.rawValue
    if mode.hasPrefix("vt") { rep["realtime"] = spec.realTime; rep["speed_priority"] = spec.speed }
    sampler.reset()
    let t0 = now()
    var frames = 0
    var el = 0.0

    if mode == "decode" {
        // encoder 在这里就是原尺寸只解码（量解码器本身）；transfer 是原尺寸解码加自己缩放
        let (reader, out) = try makeDecodeReader(asset: asset, track: vt, range: range, tenBit: spec.tenBit, size: sc == .reader ? spec.size : nil)
        let scaler = sc == .transfer ? Scaler(width: spec.size.0, height: spec.size.1, tenBit: spec.tenBit) : nil
        var dims = ""
        while let sb = out.copyNextSampleBuffer() {
            guard let pb0 = CMSampleBufferGetImageBuffer(sb) else { continue }
            let pb = scaler?.scale(pb0) ?? pb0
            if dims.isEmpty { dims = "\(CVPixelBufferGetWidth(pb))x\(CVPixelBufferGetHeight(pb))" }
            frames += 1
        }
        if reader.status != .completed { fail("解码失败") }
        el = now() - t0
        rep["decoded_size"] = dims
    } else {
        try? FileManager.default.removeItem(at: outURL)
        let w = try AVAssetWriter(outputURL: outURL, fileType: .mov)
        let vin: AVAssetWriterInput
        var videoNext: () -> CMSampleBuffer?
        var lanes: [EncodeLane] = []
        var tailURL: URL?
        if mode == "writer" {
            if sc == .transfer { fail("writer 模式只支持 --scale reader|encoder") }
            vin = AVAssetWriterInput(mediaType: .video, outputSettings: writerVideoSettings(spec))
            let (_, out) = try makeDecodeReader(asset: asset, track: vt, range: range, tenBit: spec.tenBit, size: sc == .reader ? spec.size : nil)
            videoNext = { out.copyNextSampleBuffer() }
        } else if mode == "vt" {
            vin = AVAssetWriterInput(mediaType: .video, outputSettings: nil)
            let lane = EncodeLane(asset: asset, track: vt, range: range, spec: spec, colorFrom: vfd, base: .zero)
            lanes = [lane]
            videoNext = { lane.queue.take() }
        } else if mode == "vt2" {
            vin = AVAssetWriterInput(mediaType: .video, outputSettings: nil)
            // 劈在帧起点上：不然跨中点的那一帧两条线各解一次，成片多一帧
            let idx = try await SampleIndex.load(vt)
            let mid = idx.frames[idx.frameCovering(cmt((secs / 2).rounded()))].pts
            let a = EncodeLane(asset: asset, track: vt, range: CMTimeRange(start: .zero, end: mid), spec: spec, colorFrom: vfd, base: .zero)
            let b = EncodeLane(asset: asset, track: vt, range: CMTimeRange(start: mid, end: range.end), spec: spec, colorFrom: vfd, base: mid)
            lanes = [a, b]
            // 后半写进临时段文件（时间从 0 起），和前半同时进行。
            let tail = outURL.deletingPathExtension().appendingPathExtension("tail.mov")
            tailURL = tail
            try? FileManager.default.removeItem(at: tail)
            let tw = try AVAssetWriter(outputURL: tail, fileType: .mov)
            let tin = AVAssetWriterInput(mediaType: .video, outputSettings: nil)
            tin.expectsMediaDataInRealTime = false
            tw.add(tin); tw.startWriting(); tw.startSession(atSourceTime: .zero)
            let tg = pump(tin, label: "tail", next: { b.queue.take() })
            let tailDone = DispatchSemaphore(value: 0)
            tg.notify(queue: .global()) { tw.finishWriting { tailDone.signal() } }
            var tailOut: AVAssetReaderTrackOutput?
            var tailReader: AVAssetReader?
            var tailShift = CMTime.zero   // 直通读出口给媒体时间，加上段文件的轨道平移
            videoNext = {
                if tailOut == nil, let sb = a.queue.take() { return sb }
                if tailOut == nil {
                    tailDone.wait()
                    if tw.status != .completed { fail("后半段写失败：\(tw.error?.localizedDescription ?? "")") }
                    let ta = AVURLAsset(url: tail)
                    let sem = DispatchSemaphore(value: 0)
                    var track: AVAssetTrack?
                    Task.detached { track = try? await ta.loadTracks(withMediaType: .video).first; sem.signal() }
                    sem.wait()
                    let (rd, o) = try! makePassReader(asset: ta, track: track!, range: nil)
                    tailReader = rd; tailOut = o
                    Task.detached { tailShift = (try? await trackShift(track!)) ?? .zero; sem.signal() }
                    sem.wait()
                }
                while let sb = tailOut!.copyNextSampleBuffer() {
                    if CMSampleBufferGetNumSamples(sb) == 0 { continue }
                    return retimed(sb, pts: CMSampleBufferGetPresentationTimeStamp(sb) + tailShift + mid)
                }
                _ = tailReader
                return nil
            }
        } else { fail("--mode decode|writer|vt|vt2") }
        vin.expectsMediaDataInRealTime = false
        w.add(vin)
        var ain: AVAssetWriterInput?
        var audioNext: (() -> CMSampleBuffer?)?
        if let at, let afd, !args.flag("no-audio") {
            let i = aacInput(afd); w.add(i); ain = i
            let rate = CMAudioFormatDescriptionGetStreamBasicDescription(afd)!.pointee.mSampleRate
            let s = CutAudioPCMSource(asset: asset, track: at, ps: pieces([(0, secs)]), rate: rate, gaps: try await audioGaps(at, rate: rate))
            audioNext = s.next
        }
        w.startWriting()
        w.startSession(atSourceTime: .zero)
        let gv = pump(vin, label: "v", next: { let sb = videoNext(); if sb != nil { frames += 1 }; return sb })
        let ga = ain.map { pump($0, label: "a", next: audioNext!) }
        gv.wait(); ga?.wait()
        w.endSession(atSourceTime: range.end)   // 最后一帧的时长截到时间段尾，成片不比源片长
        await w.finishWriting()
        if w.status != .completed { fail("写成片失败：\(w.error?.localizedDescription ?? "")") }
        el = now() - t0
        rep["fsync_s"] = r3(fullFsync(outURL))
        rep["output_mb"] = r3(Double(fileSize(outURL)) / 1048576)
        rep["lane_frames"] = lanes.map { $0.frames }
        if let tailURL { try? FileManager.default.removeItem(at: tailURL) }
    }
    rep["frames"] = frames
    rep["elapsed_s"] = r3(el)
    rep["fps"] = r3(Double(frames) / el)
    rep["x_realtime"] = r3(secs / el)
    rep.print()
}
