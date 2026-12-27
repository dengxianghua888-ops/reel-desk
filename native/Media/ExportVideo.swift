// 导出的视频两条路：
// - 纯剪切：逐段「重编的头 + 直通的身」，时间戳换成成片时间；下一段的头在这一段直通时先编好（验证五第 1 项）。
// - 重编码：读合成描述解码（走合成器时读合成器缩好的画面），GPU 缩到 1080p 以内（FrameScaler），优先 HEVC 硬件编码；
//   单轨直读的画面空档补黑场。
//   解码、GPU 缩放、编码三段并行：每帧解出来就交给 GPU，等下一帧解码时它在缩，编码器手里同时有几帧在编。
// 两条路都是边读边写，手里最多一段的头（不超过一个关键帧间隔）和编码器在途的几帧，内存不随片长涨。
import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

typealias SampleReceiver = any SampleSink

/// 成片的一路：系统写入端的接收器，或计时用的空接收器（只收不写）。
protocol SampleSink: AnyObject {
    nonisolated(nonsending) func append(_ sampleBuffer: ReadySample) async throws
    func finish()
}

extension AVAssetWriterInput.SampleBufferReceiver: SampleSink {}

/// 只收不写：数字节，不碰盘。量「不写盘的管线」用（ExportOptions.discardOutput）。
final class NullSink: SampleSink {
    private(set) var bytes: Int64 = 0

    nonisolated(nonsending) func append(_ sampleBuffer: ReadySample) async throws {
        bytes += Int64(sampleBuffer.withUnsafeSampleBuffer { CMSampleBufferGetTotalSampleSize($0) })
    }

    func finish() {}
}

/// 编码器最多在途几帧，多了就先收回再送。
private let encoderDepth = 6

// MARK: - 纯剪切

/// 写入的临时文件会被丢弃；自动导出随后用同一工程快照重试。
struct CutIncompatible: Error {
    let reason: String
}

func feedCut(_ pieces: [CutPiece], format: CutFormat, into receiver: SampleReceiver,
             progress: ProgressGate, makeEncoder: @escaping @Sendable (HardwareEncoder.Config) throws -> HardwareEncoder)
    async throws -> (frames: Int, reencoded: Int) {
    var frames = 0, reencoded = 0
    func startHead(_ piece: CutPiece) -> Task<[ReadySample], Error> {
        Task { try await encodeHead(piece, format: format, makeEncoder: makeEncoder) }
    }
    var nextHead = pieces.first.map(startHead)
    defer { nextHead?.cancel() }
    for (k, piece) in pieces.enumerated() {
        guard let pending = nextHead else { break }
        let head = try await withTaskCancellationHandler { try await pending.value } onCancel: { pending.cancel() }
        nextHead = k + 1 < pieces.count ? startHead(pieces[k + 1]) : nil
        for s in head {
            try await receiver.append(s)
            progress.reached(s.presentationTimeStamp + s.duration)
        }
        frames += head.count
        reencoded += head.count
        frames += try await passBody(piece, into: receiver, progress: progress)
    }
    receiver.finish()
    return (frames, reencoded)
}

/// 把一段头部的几帧解码、硬件重编（和源片同编码同尺寸，第一帧强制关键帧），按成片时间戳返回。
func encodeHead(_ p: CutPiece, format: CutFormat,
                makeEncoder: @Sendable (HardwareEncoder.Config) throws -> HardwareEncoder) async throws -> [ReadySample] {
    guard !p.head.isEmpty, let track = p.source.video else { return [] }
    let frames = p.table.frames
    let reader = try AVAssetReader(asset: p.source.asset)
    reader.timeRange = CMTimeRange(start: frames[p.head.lowerBound].pts, end: frames[p.head.upperBound - 1].end)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: decodeSettings(tenBit: format.tenBit))
    let provider = reader.outputProvider(for: output)
    try reader.start()
    defer { reader.cancelReading() }
    let encoder: HardwareEncoder
    do {
        encoder = try makeEncoder(format.headEncoderConfig)
    } catch let error as HardwareEncoder.FormatRejection {
        throw CutIncompatible(reason: "段头重编码失败（\(error.description)）")
    }
    var outputs = encoder.outputs.makeAsyncIterator()
    var encoded: [ReadySample] = []
    var inFlight = 0
    var i = p.head.lowerBound
    while i < p.head.upperBound, let s = try await provider.next() {
        try Task.checkCancellation()
        let pts = s.presentationTimeStamp   // 解码读出口给的是轨道时间
        if pts < frames[i].pts { continue }
        guard pts == frames[i].pts else {
            throw MediaError.failed("解码帧时间对不上：\(pts.seconds) 对 \(frames[i].pts.seconds)")
        }
        let (at, duration) = p.outTiming(i)
        let key = i == p.head.lowerBound
        try s.withUnsafeSampleBuffer { sb in
            guard let image = CMSampleBufferGetImageBuffer(sb) else { throw MediaError.failed("解码帧没有图像") }
            try encoder.encode(image, pts: at, duration: duration, forceKey: key)
        }
        inFlight += 1
        i += 1
        while inFlight >= encoderDepth {
            encoded.append(try await nextEncoded(&outputs))
            inFlight -= 1
        }
    }
    guard i == p.head.upperBound else { throw MediaError.failed("段头少帧：要 \(p.head.count)，解出 \(i - p.head.lowerBound)") }
    encoder.finish()
    while inFlight > 0 {
        encoded.append(try await nextEncoded(&outputs))
        inFlight -= 1
    }
    guard let first = encoded.first, isSync(first) else {
        throw CutIncompatible(reason: "重编段头未从独立关键帧开始")
    }
    // AVAssetWriter 能登记不同的样本描述，但常见 H.264 读取器仍会按前一份 SPS/PPS 解析切点。
    // 对 AVC 核对实际编码输出的配置。HEVC 沿用写入端逐段登记的样本描述。
    if let expected = format.avcConfig {
        for sample in encoded {
            let actual = sample.withUnsafeSampleBuffer { CutFormat.avcConfig(CMSampleBufferGetFormatDescription($0)) }
            guard actual == expected else { throw CutIncompatible(reason: "重编段头与源片的 H.264 参数集不一致") }
        }
    }
    return encoded
}

/// 一段的身：从关键帧起原样拷码流，只换时间戳。
func passBody(_ p: CutPiece, into receiver: SampleReceiver, progress: ProgressGate) async throws -> Int {
    guard !p.body.isEmpty, let track = p.source.video else { return 0 }
    let frames = p.table.frames
    let reader = try AVAssetReader(asset: p.source.asset)
    reader.timeRange = CMTimeRange(start: frames[p.body.lowerBound].pts, end: p.end)
    let provider = reader.outputProvider(for: AVAssetReaderTrackOutput(track: track, outputSettings: nil))
    try reader.start()
    defer { reader.cancelReading() }
    var i = p.body.lowerBound
    while i < p.body.upperBound {
        try Task.checkCancellation()
        guard let s = try await provider.next() else {
            throw MediaError.failed("直通读到头了，还差 \(p.body.upperBound - i) 帧")
        }
        let count = s.withUnsafeSampleBuffer { CMSampleBufferGetNumSamples($0) }
        if count == 0 { continue }   // 读出口在编辑边界吐的空标记
        let pts = s.presentationTimeStamp + p.table.shift   // 直通读出口给的是媒体时间
        if pts < frames[i].pts { continue }
        guard pts == frames[i].pts else {
            throw MediaError.failed("直通帧时间对不上：\(pts.seconds) 对 \(frames[i].pts.seconds)")
        }
        if i == p.body.lowerBound, !isSync(s) { throw MediaError.failed("直通段不是从关键帧开始") }
        let (at, duration) = p.outTiming(i)
        try await receiver.append(try retimed(s, pts: at, duration: duration))
        progress.reached(at + duration)
        i += 1
    }
    return p.body.count
}

// MARK: - 重编码

/// `range` 只编时间线的这一截（渲染缓存的段、导出时没命中的连续几段），成片时间戳照时间线算；第一帧强制关键帧，
/// 最后一帧截到 `range` 终点，段和段能首尾直接拼。`finish` 为假时不收尾接收器（后面还要接别的段）。
/// 合成里没有视频轨时，`spec.gaps` 要盖住整个 `range`：整段补黑场（单轨直读时只有声音的段）。
func feedTranscode(_ timeline: ComposedTimeline, spec: TranscodeSpec, range: CMTimeRange? = nil, into receiver: SampleReceiver,
                   progress: ProgressGate, finish: Bool = true, preparedEncoder: HardwareEncoder? = nil) async throws -> Int {
    let comp = timeline.composition
    let tracks = try await comp.loadTracks(withMediaType: .video)
    let start = range?.start ?? .zero
    let end = range?.end ?? MediaTime.cmTime(timeline.duration)
    let allGaps = spec.gaps.compactMap { g -> CMTimeRange? in
        let r = g.intersection(CMTimeRange(start: start, end: end))
        return r.duration > .zero ? r : nil
    }
    // 合成只定义到它自己的时长：段尾是空档时（截出来的一段），读到合成末尾为止，后面的空档照常补。
    let readable = CMTimeRange(start: start, end: min(end, MediaTime.cmTime(timeline.duration)))
    let spans: [CMTimeRange]
    if readable.duration <= .zero {
        spans = []
    } else if timeline.videoComposition != nil {
        spans = [readable]
    } else if let track = tracks.first {
        // 单轨直读跨长 GOP 剪接点时，读出口可能等不到下一个解码样本。
        // 每个编辑段用自己的 reader，读到边界就收掉，下一段独立从关键帧预读。
        spans = try await track.load(.segments).filter { !$0.isEmpty }
            .map { $0.timeMapping.target.intersection(readable) }.filter { $0.duration > .zero }
    } else {
        spans = []
    }
    guard !spans.isEmpty || allGaps == [CMTimeRange(start: start, end: end)] else {
        throw MediaError.failed("合成里没有视频轨")
    }
    let encoder = try preparedEncoder ?? HardwareEncoder(spec.encoderConfig)
    var outputs = encoder.outputs.makeAsyncIterator()
    var inFlight = 0, frames = 0
    var gaps = allGaps[...]
    func encode(_ image: CVImageBuffer, pts: CMTime, duration: CMTime) throws {
        try encoder.encode(image, pts: pts, duration: duration, forceKey: frames == 0)
        inFlight += 1
        frames += 1
    }
    let scaler = FrameScaler(width: spec.width, height: spec.height)

    func collect(down to: Int) async throws {
        while inFlight > to {
            let s = try await nextEncoded(&outputs)
            try await receiver.append(s)
            progress.reached(s.presentationTimeStamp + s.duration)
            inFlight -= 1
        }
    }
    // 单轨直读的画面空档补黑场，一段一帧。黑场要带上旁边那帧的色彩附件：附件不一样，编码器会换参数集（写入端拒收）
    // 或要做色彩转换（10 位不支持）。
    func black(like neighbour: ReadySample?) throws -> CVPixelBuffer {
        let black = try blackFrame(width: spec.width, height: spec.height, tenBit: spec.tenBit)
        neighbour?.withUnsafeSampleBuffer { sb in
            guard let image = CMSampleBufferGetImageBuffer(sb),
                  let attachments = CVBufferCopyAttachments(image, .shouldPropagate) else { return }
            CVBufferSetAttachments(black, attachments, .shouldPropagate)
        }
        return black
    }
    // 每一帧（解出来的，或黑场）先压一手：时长取到下一帧（或结尾）为止，不用读出口给的——片段末帧那个是源片里的原长，
    // 会让画面比时间线短或长几毫秒。压着的时候 GPU 在缩它；没有 GPU 就原样交给编码器，让编码器自己缩。
    // 截一截编时，盖住起点的那帧早于起点，从起点算起。
    enum Held {
        case decoded(ReadySample, FrameScaler.Pending?, at: CMTime)
        case black(CVPixelBuffer, at: CMTime)
    }
    var held: Held?
    func hold(_ s: ReadySample, at pts: CMTime) throws {
        let scaled = try scaler.map { scaler in
            try s.withUnsafeSampleBuffer { sb in
                guard let image = CMSampleBufferGetImageBuffer(sb) else { throw MediaError.failed("解码帧没有图像") }
                return try scaler.submit(image)
            }
        }
        held = .decoded(s, scaled, at: pts)
    }
    // 走合成器时，成片是画布帧率的恒定帧率，每个格点一帧。合成器每格都出一帧；万一读出口跳过了几格（压着的那帧盖过
    // 几个格点），就在每个格点各编一帧。渲染缓存按格点切段（FrameClock），整条和分段拼才一帧不差。
    func gridded(_ from: CMTime, _ to: CMTime) -> [CMTime] {
        guard let fd = spec.grid else { return [from] }
        var k = Int64((from.seconds / fd.seconds).rounded(.down))
        while k > 0, FrameClock.time(k, fd) > from { k -= 1 }
        var out = [from]
        while true {
            k += 1
            let g = FrameClock.time(k, fd)
            if g >= to { break }
            if g > from { out.append(g) }
        }
        return out
    }
    func flush(until next: CMTime) async throws {
        guard let h = held else { return }
        held = nil
        let image: CVPixelBuffer, pts: CMTime
        switch h {
        case .black(let black, let at):
            guard next > at else { return }
            (image, pts) = (black, at)
        case .decoded(let sample, let scaled, let at):
            guard next > at else { return }
            pts = at
            if let scaled {
                image = try await scaled.image()
            } else {
                nonisolated(unsafe) var decoded: CVPixelBuffer?   // 样本压在手里，图像跟着它活
                sample.withUnsafeSampleBuffer { decoded = CMSampleBufferGetImageBuffer($0) }
                guard let decoded else { throw MediaError.failed("解码帧没有图像") }
                image = decoded
            }
        }
        let starts = gridded(pts, next)
        for (i, t) in starts.enumerated() {
            let end = i + 1 < starts.count ? starts[i + 1] : next
            try encode(image, pts: t, duration: end - t)
            if i + 1 < starts.count { try await collect(down: encoderDepth - 1) }
        }
    }
    func fillGap(_ g: CMTimeRange, like neighbour: ReadySample?) async throws {
        try await flush(until: g.start)
        held = .black(try black(like: neighbour), at: g.start)
        try await collect(down: encoderDepth - 1)
    }

    var last: ReadySample?
    for span in spans {
        try Task.checkCancellation()
        guard let output = transcodeOutput(timeline, tracks, spec, shrink: scaler != nil) else {
            throw MediaError.failed("合成里没有视频轨")
        }
        // 解出来的帧不再拷一份（4K 10 位一帧 24 MB）：这里只读它（缩放写到新缓冲里）。
        output.alwaysCopiesSampleData = false
        let reader = try AVAssetReader(asset: comp)
        reader.timeRange = span
        let provider = reader.outputProvider(for: output)
        try reader.start()
        defer { reader.cancelReading() }
        while let s = try await provider.next() {
            try Task.checkCancellation()
            let pts = max(s.presentationTimeStamp, span.start)
            if pts >= span.end { break }
            // 读出口在空档里也给帧的，不要它：空档自己补黑场。
            if allGaps.contains(where: { $0.containsTime(pts) }) { continue }
            while let g = gaps.first, g.start <= pts {
                try await fillGap(g, like: s)
                gaps.removeFirst()
            }
            try await flush(until: pts)
            try hold(s, at: pts)
            last = s
            try await collect(down: encoderDepth - 1)
        }
    }
    for g in gaps { try await fillGap(g, like: last) }
    try await flush(until: end)
    encoder.finish()
    try await collect(down: 0)
    if finish { receiver.finish() }
    return frames
}

/// 重编码读合成的出口。走合成器时 `shrink` 让它直接交成片大小的帧；单轨直读交原大的。
func transcodeOutput(_ timeline: ComposedTimeline, _ tracks: [AVAssetTrack], _ spec: TranscodeSpec, shrink: Bool) -> AVAssetReaderOutput? {
    let settings = decodeSettings(tenBit: spec.tenBit)
    guard let vc = timeline.videoComposition else {
        return tracks.first.map { AVAssetReaderTrackOutput(track: $0, outputSettings: settings) }
    }
    let output = AVAssetReaderVideoCompositionOutput(videoTracks: tracks, videoSettings: settings)
    output.videoComposition = shrink ? vc.shrunk(to: CGSize(width: spec.width, height: spec.height)) : vc
    return output
}

/// 一帧黑场（视频范围：亮度 16、色度 128；10 位按高位对齐存）。
func blackFrame(width: Int, height: Int, tenBit: Bool) throws -> CVPixelBuffer {
    let format = tenBit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any]()] as CFDictionary
    var made: CVPixelBuffer?
    guard CVPixelBufferCreate(nil, width, height, format, attrs, &made) == kCVReturnSuccess, let pb = made else {
        throw MediaError.failed("建黑场帧失败")
    }
    CVPixelBufferLockBaseAddress(pb, [])
    defer { CVPixelBufferUnlockBaseAddress(pb, []) }
    for plane in 0..<2 {
        guard let base = CVPixelBufferGetBaseAddressOfPlane(pb, plane) else { continue }
        let bytes = CVPixelBufferGetBytesPerRowOfPlane(pb, plane) * CVPixelBufferGetHeightOfPlane(pb, plane)
        if tenBit {
            let v: UInt16 = (plane == 0 ? 64 : 512) << 6
            let words = base.bindMemory(to: UInt16.self, capacity: bytes / 2)
            for k in 0..<(bytes / 2) { words[k] = v }
        } else {
            memset(base, plane == 0 ? 16 : 128, bytes)
        }
    }
    return pb
}
