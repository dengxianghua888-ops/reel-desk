// 媒体小件：样本索引（不读数据）、VideoToolbox 硬件编码器、阻塞队列、写入泵。
import AVFoundation
import VideoToolbox

struct FrameInfo { let pts: CMTime; let dur: CMTime; let sync: Bool; let offset: Int64; let length: Int64 }

/// 用 AVSampleCursor 走一遍样本表，拿到每帧的显示时间、时长、是否关键帧。不读媒体数据。
struct SampleIndex {
    let frames: [FrameInfo]   // 解码顺序，时间是轨道时间（过了编辑表）
    let reordered: Bool       // 有没有 B 帧（解码顺序 ≠ 显示顺序）
    let shift: CMTime         // 轨道时间 − 媒体时间。直通读出口给媒体时间，加上它才对得上

    /// 游标给的是媒体时间；读出口给的是轨道时间（过了编辑表）。只支持一段非空编辑、1 倍速，按它平移。
    static func load(_ track: AVAssetTrack) async throws -> SampleIndex {
        SampleIndex(track: track, shift: try await trackShift(track))
    }

    init(track: AVAssetTrack, shift: CMTime = .zero) {
        guard let c = track.makeSampleCursorAtFirstSampleInDecodeOrder() else { fail("这条轨道不给样本游标") }
        var out: [FrameInfo] = []
        var reorder = false
        repeat {
            let pts = c.presentationTimeStamp + shift
            if CMTimeCompare(c.presentationTimeStamp, c.decodeTimeStamp) != 0 { reorder = true }
            let r = c.currentSampleStorageRange   // 这一帧在文件里的偏移和长度；不连续时 offset 是 -1
            out.append(FrameInfo(pts: pts, dur: c.currentSampleDuration, sync: c.currentSampleSyncInfo.sampleIsFullSync.boolValue,
                                 offset: r.offset, length: r.length))
        } while c.stepInDecodeOrder(byCount: 1) == 1
        frames = out
        reordered = reorder
        self.shift = shift
    }

    /// 覆盖时间 t 的那一帧的下标（显示时间 ≤ t 的最后一帧）。
    func frameCovering(_ t: CMTime) -> Int {
        var lo = 0, hi = frames.count - 1, ans = 0
        while lo <= hi {
            let m = (lo + hi) / 2
            if CMTimeCompare(frames[m].pts, t) <= 0 { ans = m; lo = m + 1 } else { hi = m - 1 }
        }
        return ans
    }

    /// 下标 i 之后（含 i）的第一个关键帧，没有就返回 nil。
    func nextSync(from i: Int) -> Int? {
        var j = i
        while j < frames.count { if frames[j].sync { return j }; j += 1 }
        return nil
    }

    /// 下标 i 之前（含 i）的最后一个关键帧。
    func prevSync(from i: Int) -> Int {
        var j = i
        while j > 0 { if frames[j].sync { return j }; j -= 1 }
        return 0
    }
}

/// 更底层的直通读：按样本表里的偏移，一次 pread 一大块（最多 16 MB，夹在中间的音频字节一起读进来再跳过），
/// 切成一帧一个压缩样本，不经 AVAssetReader。只支持单一格式描述、样本连续存放的源片（本样片就是）。
final class RawSampleReader {
    private let fd: Int32
    private let fmt: CMFormatDescription
    private let frames: [FrameInfo]
    private var block: CMBlockBuffer?
    private var blockStart: Int64 = 0, blockEnd: Int64 = 0
    private(set) var bytesRead: Int64 = 0

    init(path: String, fmt: CMFormatDescription, frames: [FrameInfo]) {
        fd = open(path, O_RDONLY)
        if fd < 0 { fail("打不开 \(path)") }
        self.fmt = fmt; self.frames = frames
    }
    deinit { close(fd) }

    /// 第 i 帧，时间戳用给定的成片时间。
    func sample(_ i: Int, pts: CMTime, dur: CMTime) -> CMSampleBuffer {
        let f = frames[i]
        if f.offset < 0 { fail("第 \(i) 帧不是连续存放，底层读不了") }
        if block == nil || f.offset < blockStart || f.offset + f.length > blockEnd {
            var end = f.offset + f.length
            var j = i + 1
            while j < frames.count, frames[j].offset >= end, frames[j].offset + frames[j].length - f.offset <= 16 << 20 {
                end = frames[j].offset + frames[j].length; j += 1
            }
            var bb: CMBlockBuffer?
            CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: Int(end - f.offset), blockAllocator: nil,
                                               customBlockSource: nil, offsetToData: 0, dataLength: Int(end - f.offset), flags: 0, blockBufferOut: &bb)
            guard let bb else { fail("申请读缓冲失败") }
            CMBlockBufferAssureBlockMemory(bb)
            var ptr: UnsafeMutablePointer<CChar>?
            CMBlockBufferGetDataPointer(bb, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: nil, dataPointerOut: &ptr)
            var got = 0
            while got < Int(end - f.offset) {
                let n = pread(fd, ptr! + got, Int(end - f.offset) - got, off_t(f.offset) + off_t(got))
                if n <= 0 { fail("pread 失败") }
                got += n
            }
            bytesRead += Int64(got)
            block = bb; blockStart = f.offset; blockEnd = end
        }
        var sub: CMBlockBuffer?
        CMBlockBufferCreateWithBufferReference(allocator: nil, referenceBuffer: block!, offsetToData: Int(f.offset - blockStart),
                                               dataLength: Int(f.length), flags: 0, blockBufferOut: &sub)
        var timing = CMSampleTimingInfo(duration: dur, presentationTimeStamp: pts, decodeTimeStamp: pts)
        var size = Int(f.length)
        var sb: CMSampleBuffer?
        CMSampleBufferCreateReady(allocator: nil, dataBuffer: sub, formatDescription: fmt, sampleCount: 1, sampleTimingEntryCount: 1,
                                  sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sb)
        guard let sb else { fail("拼样本失败") }
        if !f.sync, let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true) {
            let d = unsafeBitCast(CFArrayGetValueAtIndex(arr, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(d, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sb
    }
}

/// 轨道时间 − 媒体时间。只支持一段非空编辑、1 倍速。
func trackShift(_ track: AVAssetTrack) async throws -> CMTime {
    let segs = try await track.load(.segments).filter { !$0.isEmpty }
    if segs.count != 1 || segs[0].timeMapping.source.duration != segs[0].timeMapping.target.duration {
        fail("编辑表不是一段 1 倍速，本验证不支持")
    }
    let m = segs[0].timeMapping
    return m.target.start - m.source.start
}

/// 有界阻塞队列：满了 put 等，空了 take 等，close 后 take 取完返回 nil。
final class BlockingQueue<T>: @unchecked Sendable {
    private var items: [T] = []
    private var head = 0
    private var closed = false
    private let cond = NSCondition()
    private let cap: Int
    init(capacity: Int) { cap = capacity }
    func put(_ x: T) {
        cond.lock()
        while items.count - head >= cap && !closed { cond.wait() }
        items.append(x)
        cond.broadcast(); cond.unlock()
    }
    func close() { cond.lock(); closed = true; cond.broadcast(); cond.unlock() }
    func take() -> T? {
        cond.lock(); defer { cond.unlock() }
        while head == items.count && !closed { cond.wait() }
        if head == items.count { return nil }
        let x = items[head]; head += 1
        if head > 256 { items.removeFirst(head); head = 0 }
        cond.broadcast()
        return x
    }
}

/// 把一个「取下一个样本」的源接到写入端的一路输入上；取完就 markAsFinished。
func pump(_ input: AVAssetWriterInput, label: String, next: @escaping () -> CMSampleBuffer?, onBytes: ((Int) -> Void)? = nil) -> DispatchGroup {
    let g = DispatchGroup()
    g.enter()
    let q = DispatchQueue(label: "pump.\(label)")
    var done = false
    input.requestMediaDataWhenReady(on: q) {
        if done { return }
        while input.isReadyForMoreMediaData {
            guard let sb = next() else { input.markAsFinished(); done = true; g.leave(); return }
            onBytes?(sampleBytes(sb))
            if !input.append(sb) { fail("写入失败（\(label)）") }
        }
    }
    return g
}

enum Codec: String { case hevc, h264 }

struct EncoderConfig {
    var codec: Codec = .hevc
    var width = 1920
    var height = 1080
    var tenBit = false
    var bitrate = 8_000_000
    var realTime = false
    var speed = true            // PrioritizeEncodingSpeedOverQuality
    var reorder = false         // 允许 B 帧
    var keyInterval = 60
    var colorFrom: CMFormatDescription? = nil
}

/// VTCompressionSession 包装。编出来的样本按顺序回调；最多 8 帧在途，满了 encode 会等。
final class HWEncoder: @unchecked Sendable {
    let session: VTCompressionSession
    private let inflight = DispatchSemaphore(value: 8)
    private let onOutput: (CMSampleBuffer) -> Void
    private(set) var encodedBytes = 0

    init(_ cfg: EncoderConfig, onOutput: @escaping (CMSampleBuffer) -> Void) {
        self.onOutput = onOutput
        let codec: CMVideoCodecType = cfg.codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        let spec: [CFString: Any] = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true]
        let pixfmt = cfg.tenBit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let srcAttrs: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: pixfmt, kCVPixelBufferWidthKey: cfg.width,
                                         kCVPixelBufferHeightKey: cfg.height, kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any]]
        var s: VTCompressionSession?
        let st = VTCompressionSessionCreate(allocator: nil, width: Int32(cfg.width), height: Int32(cfg.height), codecType: codec,
                                            encoderSpecification: spec as CFDictionary, imageBufferAttributes: srcAttrs as CFDictionary,
                                            compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        guard st == noErr, let s else { fail("建硬件编码器失败 \(st)") }
        session = s
        func set(_ k: CFString, _ v: Any) {
            let r = VTSessionSetProperty(s, key: k, value: v as CFTypeRef)
            if r != noErr { FileHandle.standardError.write("编码器不认 \(k) = \(v)（\(r)）\n".data(using: .utf8)!) }
        }
        set(kVTCompressionPropertyKey_RealTime, cfg.realTime)
        set(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, cfg.speed)
        set(kVTCompressionPropertyKey_AllowFrameReordering, cfg.reorder)
        set(kVTCompressionPropertyKey_AverageBitRate, cfg.bitrate)
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, cfg.keyInterval)
        if cfg.codec == .hevc {
            set(kVTCompressionPropertyKey_ProfileLevel, cfg.tenBit ? kVTProfileLevel_HEVC_Main10_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel)
        } else {
            set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_AutoLevel)
        }
        if let fd = cfg.colorFrom, let ext = CMFormatDescriptionGetExtensions(fd) as? [CFString: Any] {
            if let v = ext[kCMFormatDescriptionExtension_ColorPrimaries] { set(kVTCompressionPropertyKey_ColorPrimaries, v) }
            if let v = ext[kCMFormatDescriptionExtension_TransferFunction] { set(kVTCompressionPropertyKey_TransferFunction, v) }
            if let v = ext[kCMFormatDescriptionExtension_YCbCrMatrix] { set(kVTCompressionPropertyKey_YCbCrMatrix, v) }
        }
        VTCompressionSessionPrepareToEncodeFrames(s)
    }

    var pixelBufferPool: CVPixelBufferPool? { VTCompressionSessionGetPixelBufferPool(session) }

    func encode(_ pb: CVImageBuffer, pts: CMTime, duration: CMTime, forceKey: Bool = false) {
        inflight.wait()
        let props: CFDictionary? = forceKey ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let st = VTCompressionSessionEncodeFrame(session, imageBuffer: pb, presentationTimeStamp: pts, duration: duration,
                                                 frameProperties: props, infoFlagsOut: nil) { [self] status, _, sb in
            defer { inflight.signal() }
            guard status == noErr, let sb else { fail("编码失败 \(status)") }
            encodedBytes += sampleBytes(sb)
            onOutput(sb)
        }
        if st != noErr { fail("送帧失败 \(st)") }
    }

    func finish() {
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(session)
    }
}

/// 解码读出口：给定时间段，按显示顺序吐像素帧。可选在解码端缩放。
func makeDecodeReader(asset: AVAsset, track: AVAssetTrack, range: CMTimeRange?, tenBit: Bool,
                      size: (Int, Int)? = nil) throws -> (AVAssetReader, AVAssetReaderTrackOutput) {
    let reader = try AVAssetReader(asset: asset)
    if let range { reader.timeRange = range }
    var settings: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String:
        tenBit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]]
    if let size { settings[kCVPixelBufferWidthKey as String] = size.0; settings[kCVPixelBufferHeightKey as String] = size.1 }
    let out = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
    out.alwaysCopiesSampleData = false
    reader.add(out)
    if !reader.startReading() { fail("开读失败：\(reader.error?.localizedDescription ?? "")") }
    return (reader, out)
}

/// 直通读出口：压缩样本原样吐出（解码顺序）。
func makePassReader(asset: AVAsset, track: AVAssetTrack, range: CMTimeRange?) throws -> (AVAssetReader, AVAssetReaderTrackOutput) {
    let reader = try AVAssetReader(asset: asset)
    if let range { reader.timeRange = range }
    let out = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
    out.alwaysCopiesSampleData = false
    reader.add(out)
    if !reader.startReading() { fail("开读失败：\(reader.error?.localizedDescription ?? "")") }
    return (reader, out)
}

func formatDescription(_ track: AVAssetTrack) async throws -> CMFormatDescription {
    guard let fd = try await track.load(.formatDescriptions).first else { fail("轨道没有格式描述") }
    return fd
}
