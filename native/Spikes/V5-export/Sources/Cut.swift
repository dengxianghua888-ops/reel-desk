// 验证五 · 第 1 项：纯剪切，不重编码（智能渲染）。
// 每段 [a, b)：覆盖 a 的那一帧如果不是关键帧，就把它到下一个关键帧之前的几帧解码、硬件重编（头）；
// 从下一个关键帧到 b 之前的帧原样拷贝码流（身）。源片没有 B 帧，所以段尾可以停在任意帧上，不用重编。
// 音频两种：aac = 解成 PCM、按采样精确切、整条连续重编一次 AAC；copy = AAC 包原样拷，按包对齐。
import AVFoundation

struct Piece { let a: CMTime; let b: CMTime; let offset: CMTime }   // 源片上的 [a, b)，放到成片的 offset

func pieces(_ ranges: [(Double, Double)]) -> [Piece] {
    var off = CMTime.zero
    return ranges.map { r in
        let p = Piece(a: cmt(r.0), b: cmt(r.1), offset: off)
        off = off + (p.b - p.a)
        return p
    }
}

/// 默认三段，切点和 12-09 的 export.swift 一样（故意不落在关键帧上）。
func defaultRanges(total: Double) -> [(Double, Double)] {
    [(0.37, total * 0.2), (total * 0.3 + 0.41, total * 0.667), (total * 0.75 + 0.23, total - 0.5)]
}

func parseRanges(_ s: String) -> [(Double, Double)] {
    s.split(separator: ",").map { part in
        let xs = part.split(separator: "-").compactMap { Double($0) }
        if xs.count != 2 { fail("段写法是 起-止,起-止：\(s)") }
        return (xs[0], xs[1])
    }
}

/// 一段在源片上的帧计划。
struct PiecePlan {
    let piece: Piece
    let head: Range<Int>   // 要重编的帧（下标），可能为空
    let body: Range<Int>   // 直通的帧
}

func plan(_ idx: SampleIndex, _ ps: [Piece]) -> [PiecePlan] {
    ps.map { p in
        let first = idx.frameCovering(p.a)
        var end = first
        while end < idx.frames.count && CMTimeCompare(idx.frames[end].pts, p.b) < 0 { end += 1 }
        let k = idx.frames[first].sync ? first : (idx.nextSync(from: first + 1) ?? end)
        let k1 = min(k, end)
        return PiecePlan(piece: p, head: first..<k1, body: k1..<end)
    }
}

/// 源片第 i 帧在成片上的时间和时长（段尾截到 b）。每段第一帧从 a 开始显示：
/// a 落在帧中间时截掉前半；a 早于这一帧时（源片开头有空白）把它提前，成片里不留空编辑。
/// 这和系统解码读出口对段起点的处理一致。
func outTiming(_ idx: SampleIndex, _ pp: PiecePlan, _ i: Int) -> (CMTime, CMTime) {
    let f = idx.frames[i]
    let p = pp.piece
    let start = i == pp.head.lowerBound ? p.a : CMTimeMaximum(f.pts, p.a)
    let end = CMTimeMinimum(f.pts + f.dur, p.b)
    return (p.offset + (start - p.a), end - start)
}

/// 把一段头部的几帧解码、硬件重编，按成片时间戳返回压缩样本。
func encodeHead(asset: AVAsset, track: AVAssetTrack, idx: SampleIndex, pp: PiecePlan,
                fd: CMFormatDescription, bitrate: Int, effect: ((CVPixelBuffer) -> Void)? = nil) throws -> [CMSampleBuffer] {
    if pp.head.isEmpty { return [] }
    let dims = CMVideoFormatDescriptionGetDimensions(fd)
    let r = CMTimeRange(start: idx.frames[pp.head.lowerBound].pts, end: idx.frames[pp.head.upperBound - 1].pts + idx.frames[pp.head.upperBound - 1].dur)
    let (reader, out) = try makeDecodeReader(asset: asset, track: track, range: r, tenBit: true)
    var cfg = EncoderConfig()
    cfg.codec = .hevc; cfg.width = Int(dims.width); cfg.height = Int(dims.height); cfg.tenBit = true
    cfg.bitrate = bitrate; cfg.keyInterval = 100_000; cfg.colorFrom = fd
    let lock = NSLock()
    var encoded: [CMSampleBuffer] = []
    let enc = HWEncoder(cfg) { sb in lock.lock(); encoded.append(sb); lock.unlock() }
    var i = pp.head.lowerBound
    while let sb = out.copyNextSampleBuffer() {
        let pts = CMSampleBufferGetPresentationTimeStamp(sb)
        guard i < pp.head.upperBound else { break }
        if CMTimeCompare(pts, idx.frames[i].pts) < 0 { continue }
        if CMTimeCompare(pts, idx.frames[i].pts) != 0 { fail("解码帧时间对不上：\(pts.seconds) vs \(idx.frames[i].pts.seconds)") }
        guard let pb = CMSampleBufferGetImageBuffer(sb) else { continue }
        effect?(pb)
        let (opts, odur) = outTiming(idx, pp, i)
        enc.encode(pb, pts: opts, duration: odur, forceKey: i == pp.head.lowerBound)
        i += 1
    }
    reader.cancelReading()
    enc.finish()
    if i != pp.head.upperBound || encoded.count != pp.head.count { fail("段头少帧：要 \(pp.head.count)，编了 \(encoded.count)") }
    return encoded
}

/// 视频源：逐段吐「重编的头 + 直通的身」，时间戳已换成成片时间。
final class CutVideoSource: @unchecked Sendable {
    let asset: AVAsset, track: AVAssetTrack, idx: SampleIndex, plans: [PiecePlan]
    private var heads: [[CMSampleBuffer]?]
    private let headReady: [DispatchSemaphore]
    private var pi = 0, hi = 0, bi = 0
    private var bodyOut: AVAssetReaderTrackOutput?
    private var bodyReader: AVAssetReader?
    private var bodyStarted = false

    private(set) var headFrames = 0, bodyFrames = 0
    var headSeconds = 0.0
    var raw: RawSampleReader?      // 设了就用底层直通读，不经 AVAssetReader

    init(asset: AVAsset, track: AVAssetTrack, idx: SampleIndex, plans: [PiecePlan], fd: CMFormatDescription, bitrate: Int) {
        self.asset = asset; self.track = track; self.idx = idx; self.plans = plans
        heads = Array(repeating: nil, count: plans.count)
        headReady = plans.map { _ in DispatchSemaphore(value: 0) }
        // 各段的头并发重编，和前一段的直通重叠。
        let lock = NSLock()
        for (k, pp) in plans.enumerated() {
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                let t = now()
                let h = (try? encodeHead(asset: asset, track: track, idx: idx, pp: pp, fd: fd, bitrate: bitrate)) ?? []
                lock.lock(); heads[k] = h; headSeconds += now() - t; lock.unlock()
                headReady[k].signal()
            }
        }
    }

    func next() -> CMSampleBuffer? {
        while pi < plans.count {
            let pp = plans[pi]
            if hi == 0 && !bodyStarted { headReady[pi].wait(); headReady[pi].signal() }
            if let h = heads[pi], hi < h.count { hi += 1; headFrames += 1; return h[hi - 1] }
            if !bodyStarted {
                bodyStarted = true
                bi = pp.body.lowerBound
                if raw == nil && !pp.body.isEmpty {
                    let r = CMTimeRange(start: idx.frames[pp.body.lowerBound].pts, end: pp.piece.b)
                    (bodyReader, bodyOut) = try! makePassReader(asset: asset, track: track, range: r)
                }
            }
            if bi < pp.body.upperBound {
                let (opts, odur) = outTiming(idx, pp, bi)
                if let raw {
                    let sb = raw.sample(bi, pts: opts, dur: odur)
                    bi += 1; bodyFrames += 1
                    return sb
                }
                guard let sb = bodyOut!.copyNextSampleBuffer() else { fail("直通读到头了，还差 \(pp.body.upperBound - bi) 帧") }
                if CMSampleBufferGetNumSamples(sb) == 0 { continue }       // 读出口在编辑边界吐的空标记
                let pts = CMSampleBufferGetPresentationTimeStamp(sb) + idx.shift   // 直通出口给的是媒体时间
                if CMTimeCompare(pts, idx.frames[bi].pts) < 0 { continue }
                if CMTimeCompare(pts, idx.frames[bi].pts) != 0 { fail("直通帧时间对不上：\(pts.seconds) vs \(idx.frames[bi].pts.seconds)") }
                if bi == pp.body.lowerBound && !isSync(sb) { fail("直通段不是从关键帧开始") }
                bi += 1; bodyFrames += 1
                return retimed(sb, pts: opts, duration: odur)
            }
            bodyReader?.cancelReading(); bodyReader = nil; bodyOut = nil; bodyStarted = false
            heads[pi] = nil
            pi += 1; hi = 0
        }
        return nil
    }
}

/// 源片音轨时间戳上的空洞 [起, 止)（轨道时间，秒）。AAC 每包解出 1024 个采样，包时长大于 1024 的部分就是空洞。
/// 这块样片每分钟有一个 512 采样（10.7 毫秒）的空洞。解码读出口一口气读过去会把空洞吃掉（后面的采样照样连着出，
/// 时间戳不跳）；从中途开读时按源片时间线对齐，但开读点紧挨在空洞后面时（预滚包跨着空洞）会多裁 512 个采样。
func audioGaps(_ track: AVAssetTrack, rate: Double) async throws -> [(Double, Double)] {
    let idx = try await SampleIndex.load(track)
    let pkt = 1024 / rate
    return idx.frames.compactMap { f in
        let d = f.dur.seconds
        return d > pkt + 0.5 / rate ? (f.pts.seconds + pkt, f.pts.seconds + d) : nil
    }
}

/// 音频源（aac 模式）：解成 PCM，按源片时间线逐采样摆好（空洞补零），接成连续时间，交给写入端编一次 AAC。
/// 每段一个读出口，从段起点前 0.2 秒开读（避开紧挨空洞之后的位置），一口气读到段尾；
/// 读出口时间 = 源片时间 − 开读以来跨过的空洞，走到空洞就补零。
final class CutAudioPCMSource: @unchecked Sendable {
    let asset: AVAsset, track: AVAssetTrack, ps: [Piece], rate: Double, gaps: [(Double, Double)]
    private var k = 0
    private var reader: AVAssetReader?
    private var out: AVAssetReaderTrackOutput?
    private var cur: CMSampleBuffer?          // 读出口当前这块缓冲（可能只用了前一部分）
    private var written: Int64 = 0            // 已经吐出的采样数
    private var pieceStart: Int64 = 0, pieceEnd: Int64 = 0
    private var readStart = 0.0
    private var started = false
    private var fmt: CMFormatDescription?
    nonisolated(unsafe) static var paddedTotal = 0   // 补零的采样数（空洞，以及读出口给不够时）

    init(asset: AVAsset, track: AVAssetTrack, ps: [Piece], rate: Double, gaps: [(Double, Double)]) {
        self.asset = asset; self.track = track; self.ps = ps; self.rate = rate; self.gaps = gaps
    }

    static let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32,
                                          AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false]

    /// n 个采样的静音，放在成片第 at 个采样处。
    private func silence(_ n: Int, at: Int64) -> CMSampleBuffer {
        guard let fmt, let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmt)?.pointee else { fail("没有音频格式，补不了静音") }
        let bytes = n * Int(asbd.mBytesPerFrame)
        var bb: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes, blockAllocator: nil, customBlockSource: nil,
                                           offsetToData: 0, dataLength: bytes, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &bb)
        CMBlockBufferFillDataBytes(with: 0, blockBuffer: bb!, offsetIntoDestination: 0, dataLength: bytes)
        var sb: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: bb!, formatDescription: fmt, sampleCount: n,
                                                             presentationTimeStamp: CMTime(value: at, timescale: CMTimeScale(rate)),
                                                             packetDescriptions: nil, sampleBufferOut: &sb)
        Self.paddedTotal += n
        written += Int64(n)
        return sb!
    }

    private func endPiece() { reader?.cancelReading(); reader = nil; out = nil; cur = nil; started = false; k += 1 }

    func next() -> CMSampleBuffer? {
        let eps = 0.5 / rate
        while k < ps.count {
            let p = ps[k]
            if !started {
                started = true; pieceStart = written
                pieceEnd = Int64(((p.offset + p.b - p.a).seconds * rate).rounded())
                var s0 = max(0, p.a.seconds - 0.2)
                if let g = gaps.first(where: { s0 > $0.0 - eps && s0 < $0.1 + 0.05 }) { s0 = max(0, g.0 - 0.1) }   // 别落在空洞里或紧挨其后
                readStart = s0
                let rd = try! AVAssetReader(asset: asset)
                rd.timeRange = CMTimeRange(start: cmt(s0), end: p.b + cmt(0.2))
                let o = AVAssetReaderTrackOutput(track: track, outputSettings: Self.settings)
                o.alwaysCopiesSampleData = false
                rd.add(o); rd.startReading()
                reader = rd; out = o
            }
            if written >= pieceEnd { endPiece(); continue }
            let now = p.a.seconds + Double(written - pieceStart) / rate   // 下一个要的采样在源片上的时间
            if fmt != nil, let g = gaps.first(where: { $0.0 <= now + eps && now < $0.1 - eps }) {   // 在空洞里：补零到空洞尾
                return silence(max(1, min(Int(((g.1 - now) * rate).rounded()), Int(pieceEnd - written))), at: written)
            }
            let lag = gaps.filter { $0.0 >= readStart - eps && $0.1 <= now + eps }.reduce(0.0) { $0 + $1.1 - $1.0 }
            let stop = min(pieceEnd, gaps.first(where: { $0.0 > now + eps }).map { pieceStart + Int64((($0.0 - p.a.seconds) * rate).rounded()) } ?? pieceEnd)
            if cur == nil { cur = out!.copyNextSampleBuffer() }
            guard let sb = cur else {   // 读出口给完了（到了源片音轨尾）：中间的段补零保音画对齐；最后一段照源片原样
                if k < ps.count - 1 && fmt != nil { return silence(Int(pieceEnd - written), at: written) }
                endPiece(); continue
            }
            let n = CMSampleBufferGetNumSamples(sb)
            if fmt == nil { fmt = CMSampleBufferGetFormatDescription(sb) }
            let from = Int(((now - lag - CMSampleBufferGetPresentationTimeStamp(sb).seconds) * rate).rounded())
            if n == 0 || from >= n { cur = nil; continue }
            if from < 0 { return silence(-from, at: written) }   // 读出口中间断档：补零
            var len = min(n - from, Int(stop - written))
            if len <= 0 { len = min(n - from, Int(pieceEnd - written)) }
            var sub: CMSampleBuffer?
            CMSampleBufferCopySampleBufferForRange(allocator: nil, sampleBuffer: sb, sampleRange: CFRange(location: from, length: len), sampleBufferOut: &sub)
            guard let sub else { fail("切 PCM 失败") }
            let r = retimed(sub, pts: CMTime(value: written, timescale: CMTimeScale(rate)), duration: CMTime(value: 1, timescale: CMTimeScale(rate)))
            written += Int64(len)
            if from + len >= n { cur = nil }
            return r
        }
        return nil
    }
}

/// 音频源（copy 模式）：AAC 包原样拷。每段取离 a 最近的包起、到离 b 最近的包止；
/// 包的时间戳照源片时间线平移（源片的空洞原样留在时间戳上），接缝处不和前一包重叠。
final class CutAudioCopySource: @unchecked Sendable {
    let asset: AVAsset, track: AVAssetTrack, ps: [Piece], rate: Double, shift: Double
    private var queue: [CMSampleBuffer] = []
    private var k = 0, nextFree: Int64 = 0

    init(asset: AVAsset, track: AVAssetTrack, ps: [Piece], rate: Double, shift: CMTime) {
        self.asset = asset; self.track = track; self.ps = ps; self.rate = rate; self.shift = shift.seconds
    }

    func next() -> CMSampleBuffer? {
        while queue.isEmpty && k < ps.count {
            let p = ps[k]; k += 1
            let half = 512.0 / rate
            let rd = try! AVAssetReader(asset: asset)
            rd.timeRange = CMTimeRange(start: CMTimeMaximum(.zero, p.a - cmt(0.1)), end: p.b + cmt(0.2))
            let o = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            rd.add(o); rd.startReading()
            var done = false
            while !done, let sb = o.copyNextSampleBuffer() {
                for j in 0..<CMSampleBufferGetNumSamples(sb) {
                    var one: CMSampleBuffer?
                    CMSampleBufferCopySampleBufferForRange(allocator: nil, sampleBuffer: sb, sampleRange: CFRange(location: j, length: 1), sampleBufferOut: &one)
                    guard let one else { fail("切 AAC 包失败") }
                    let t = CMSampleBufferGetPresentationTimeStamp(one).seconds + shift   // 直通出口是媒体时间，换成轨道时间
                    if t < p.a.seconds - half { continue }
                    if t >= p.b.seconds - half { done = true; break }
                    let at = max(nextFree, Int64(((t - p.a.seconds + p.offset.seconds) * rate).rounded()))
                    queue.append(retimed(one, pts: CMTime(value: at, timescale: CMTimeScale(rate)), duration: CMTime(value: 1024, timescale: CMTimeScale(rate))))
                    nextFree = at + 1024
                }
            }
            rd.cancelReading()
        }
        return queue.isEmpty ? nil : queue.removeFirst()
    }
}

func runCut(_ args: Args) async throws {
    let src = URL(fileURLWithPath: args.positional[1])
    let sink = args.str("sink", "file")          // file | null
    let audioMode = args.str("audio", "aac")     // aac | copy | none
    let asset = AVURLAsset(url: src, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
    let total = try await asset.load(.duration).seconds
    let vt = try await asset.loadTracks(withMediaType: .video)[0]
    let at = try await asset.loadTracks(withMediaType: .audio).first
    let vfd = try await formatDescription(vt)
    let ranges = args.options["ranges"].map(parseRanges) ?? defaultRanges(total: total)
    let ps = pieces(ranges)
    var rep = Report()
    let t0 = now()
    sampler.reset()
    let idx = try await SampleIndex.load(vt)
    if idx.reordered { fail("源片有 B 帧：段尾也要智能渲染，本验证没实现") }
    let plans = plan(idx, ps)
    rep["index_ms"] = r3((now() - t0) * 1000)
    let video = CutVideoSource(asset: asset, track: vt, idx: idx, plans: plans, fd: vfd, bitrate: args.int("head-bitrate", 30_000_000))
    let readerMode = args.str("reader", "avf")   // avf = AVAssetReader 直通；raw = 按样本表 pread
    if readerMode == "raw" {
        if try await vt.load(.formatDescriptions).count != 1 { fail("底层读只支持单一格式描述") }
        video.raw = RawSampleReader(path: src.path, fmt: vfd, frames: idx.frames)
    }
    var rate = 48000.0
    var afd: CMFormatDescription?
    var aShift = CMTime.zero
    var gaps: [(Double, Double)] = []
    if let at {
        afd = try await formatDescription(at); rate = CMAudioFormatDescriptionGetStreamBasicDescription(afd!)!.pointee.mSampleRate
        aShift = try await trackShift(at)
        gaps = try await audioGaps(at, rate: rate)
    }
    let audioNext: (() -> CMSampleBuffer?)? = {
        guard let at, audioMode != "none" else { return nil }
        if audioMode == "copy" { let s = CutAudioCopySource(asset: asset, track: at, ps: ps, rate: rate, shift: aShift); return s.next }
        let s = CutAudioPCMSource(asset: asset, track: at, ps: ps, rate: rate, gaps: gaps); return s.next
    }()
    var vBytes = 0, aBytes = 0
    var el = 0.0
    let outURL = URL(fileURLWithPath: args.str("out", "cut.mov"))
    if sink == "null" {
        // 不写盘：两路各自拉到底，只数字节。量的是读加智能渲染的管线吞吐。
        let g = DispatchGroup()
        DispatchQueue.global().async(group: g) { while let sb = video.next() { vBytes += sampleBytes(sb) } }
        if let audioNext { DispatchQueue.global().async(group: g) { while let sb = audioNext() { aBytes += sampleBytes(sb) } } }
        g.wait()
        el = now() - t0
    } else {
        try? FileManager.default.removeItem(at: outURL)
        let w = try AVAssetWriter(outputURL: outURL, fileType: .mov)
        let vin = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: vfd)
        vin.expectsMediaDataInRealTime = false
        w.add(vin)
        var ain: AVAssetWriterInput?
        if audioNext != nil {
            let s: [String: Any]? = audioMode == "copy" ? nil :
                [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: CMAudioFormatDescriptionGetStreamBasicDescription(afd!)!.pointee.mChannelsPerFrame, AVEncoderBitRateKey: 160_000]
            let i = AVAssetWriterInput(mediaType: .audio, outputSettings: s, sourceFormatHint: audioMode == "copy" ? afd : nil)
            i.expectsMediaDataInRealTime = false
            w.add(i); ain = i
        }
        w.startWriting()
        w.startSession(atSourceTime: .zero)
        let gv = pump(vin, label: "v", next: video.next) { vBytes += $0 }
        let ga = ain.map { pump($0, label: "a", next: audioNext!) { aBytes += $0 } }
        gv.wait(); ga?.wait()
        await w.finishWriting()
        if w.status != .completed { fail("写成片失败：\(w.error?.localizedDescription ?? "")") }
        el = now() - t0
        rep["fsync_s"] = r3(fullFsync(outURL))
        rep["output_mb"] = r3(Double(fileSize(outURL)) / 1048576)
    }
    let outDur = ps.last.map { ($0.offset + $0.b - $0.a).seconds } ?? 0
    rep["test"] = "cut"; rep["sink"] = sink; rep["audio"] = audioMode; rep["reader"] = readerMode
    rep["ranges"] = ranges.map { [r3($0.0), r3($0.1)] }
    rep["source_s"] = r3(total); rep["output_s"] = r3(outDur)
    rep["head_frames"] = video.headFrames; rep["body_frames"] = video.bodyFrames
    rep["head_encode_cpu_s"] = r3(video.headSeconds)
    rep["audio_padded_samples"] = CutAudioPCMSource.paddedTotal
    rep["source_audio_gaps"] = gaps.count
    rep["elapsed_s"] = r3(el); rep["x_realtime"] = r3(outDur / el)
    rep["video_mb"] = r3(Double(vBytes) / 1048576); rep["audio_mb"] = r3(Double(aBytes) / 1048576)
    rep["mb_per_s"] = r3(Double(vBytes + aBytes) / 1048576 / el)
    rep.print()
}
