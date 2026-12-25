// 导出的音频：解成 PCM，按包时间戳摆进成片（源片时间戳上的空洞补零），整条连续交给写入端编一次 AAC。
// 不走码流拷贝：AVAssetWriter 直通写音频会把包挤成连续，空洞丢掉、越往后越早（验证五）。
//
// 每条轨一个读头（TrackPCM），逐片段从源片直接读、自己解（AudioDecoder.swift，固定块，每次解出来一样），照验证五
// CutAudioPCMSource 的做法：每段从段起点前 0.2 秒开读（避开紧挨空洞之后）；解码一口气读过空洞会把它吃掉、后面的采样
// 接着出、时间不跳，所以「解出来的时间 = 源片时间 − 开读以来跨过的空洞」；走到空洞就补零。
// 混音自己做，不用系统的混音读出口（它在片段中间开读时预读、裁头的多少每次不一样，同一棵树导两次不逐样本相同）：
// 每次 4096 帧，各轨乘上片段的音量（Volume.swift，和预览同一个倍数）逐样本加起来。手里只有每轨当前那一块，内存和时长
// 无关。结尾不够补零，成片音频正好和画面一样长。
import AVFoundation
import CoreMedia
import Foundation

struct PCMSpec: Sendable {
    let rate: Double
    let channels: Int

    /// 跟第一条有音频的素材走：采样率照抄，声道最多 2。
    static func from(_ track: AVAssetTrack) async throws -> PCMSpec {
        let fd = try await track.load(.formatDescriptions).first
        let asbd = fd.flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee }
        let rate = (asbd?.mSampleRate ?? 0) > 0 ? asbd!.mSampleRate : 48_000
        return PCMSpec(rate: rate, channels: min(2, max(1, Int(asbd?.mChannelsPerFrame ?? 2))))
    }

    func samples(_ seconds: Double) -> Int64 { Int64((seconds * rate).rounded()) }
}

/// 保留 PCM 的采样率和声道。低采样率的 AAC 编码器不一定接受预设的 160 kbps。
struct AACEncoding: Sendable {
    let spec: PCMSpec
    let bitRate: Int
    let note: String?

    init(_ spec: PCMSpec, requested: Int) throws {
        let format = "AAC \(spec.rate) Hz、\(spec.channels) 声道"
        guard requested > 0 else { throw MediaError.invalid("\(format) 的码率必须大于 0，给的是 \(requested) bps") }
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: spec.rate,
                                       AVNumberOfChannelsKey: spec.channels]
        guard let pcm = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: spec.rate,
                                      channels: AVAudioChannelCount(spec.channels), interleaved: true),
              let aac = AVAudioFormat(settings: settings),
              let converter = AVAudioConverter(from: pcm, to: aac),
              let rates = converter.applicableEncodeBitRates?.map(\.intValue), let minimum = rates.min() else {
            throw MediaError.unsupported("\(format) 没有可用的编码参数（请求 \(requested) bps）")
        }
        self.spec = spec
        bitRate = rates.filter { $0 <= requested }.max() ?? minimum
        note = bitRate == requested ? nil : "\(format) 不支持 \(requested) bps，改用 \(bitRate) bps"
    }

    var settings: [String: Any] {
        [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: spec.rate, AVNumberOfChannelsKey: spec.channels,
         AVEncoderBitRateKey: bitRate]
    }

    var description: String { "AAC \(spec.rate) Hz、\(spec.channels) 声道、\(bitRate) bps" }
}

/// 一条轨上的一段音频：源片 [from, to)（秒）放在成片 [start, end)（采样），乘片段的音量。源片没有音频时这一段是静音。
struct AudioPiece: Sendable {
    let source: SourceMedia
    let from: Double
    let to: Double
    let start: Int64
    let end: Int64
    let volume: Volume
}

/// 每条轨的片段，按起点排好。
typealias AudioPlan = [[AudioPiece]]

func feedAudio(_ timeline: ComposedTimeline, plan: AudioPlan, spec: PCMSpec, into receiver: SampleReceiver,
               progress: ProgressGate?) async throws -> Int64 {
    let out = PCMOut(spec: try PCMWriter(spec), receiver: receiver, progress: progress,
                     total: spec.samples(MediaTime.seconds(timeline.duration)))
    let tracks = plan.map { TrackPCM($0, spec: spec) }
    var mix = [Float](repeating: 0, count: 4096 * spec.channels)
    while out.written < out.total {
        try Task.checkCancellation()
        let n = Int(min(4096, out.total - out.written))
        for i in mix.indices { mix[i] = 0 }
        for t in tracks { try await t.add(n, into: &mix) }
        try await out.write(mix, frames: n)
    }
    receiver.finish()
    return out.written
}

/// 一条轨的读头：按片段照验证五读（一段一个解码器，从段起点前 0.2 秒开读，按「源片时间 − 跨过的空洞」对位，
/// 空洞补零），片段之外是静音。`add` 每次往下走 n 帧，乘好音量加进混音。
private final class TrackPCM {
    private let pieces: [AudioPiece]
    private let spec: PCMSpec
    private var index = 0
    /// 下一个采样在成片上的位置。
    private var at: Int64 = 0
    private var open: Open?

    /// 正在读的那段：解码器（从段起点前 0.2 秒开读）、源片的空洞、手里那一块。
    private final class Open {
        let decoder: AudioDecoder?
        let gaps: [(start: Double, end: Double)]
        var block: PCMBlock?
        var exhausted = false

        init(_ p: AudioPiece, spec: PCMSpec) async throws {
            let gaps = p.source.audioGaps.map { (start: $0.start.seconds, end: $0.end.seconds) }
            let eps = 0.5 / spec.rate
            var readStart = max(0, p.from - 0.2)
            if let g = gaps.first(where: { readStart > $0.start - eps && readStart < $0.end + 0.05 }) {
                readStart = max(0, g.start - 0.1)   // 别落在空洞里或紧挨其后
            }
            self.gaps = gaps
            guard let track = p.source.audio else { (decoder, exhausted) = (nil, true); return }
            decoder = try await AudioDecoder(track, of: p.source.asset, from: readStart, to: p.to + 0.2, spec: spec)
        }
    }

    init(_ pieces: [AudioPiece], spec: PCMSpec) {
        self.pieces = pieces
        self.spec = spec
    }

    func add(_ n: Int, into mix: inout [Float]) async throws {
        let base = at, end = at + Int64(n), rate = spec.rate, eps = 0.5 / rate, ch = spec.channels
        while at < end {
            while index < pieces.count, pieces[index].end <= at { (index, open) = (index + 1, nil) }
            guard index < pieces.count else { at = end; break }
            let p = pieces[index]
            if at < p.start { at = min(end, p.start); continue }
            if open == nil { open = try await Open(p, spec: spec) }
            guard let o = open else { continue }
            if o.exhausted { at = min(end, p.end); continue }   // 没有声音，或解完了（到了源片音轨尾）
            let now = p.from + Double(at - p.start) / rate   // 下一个要的采样在源片上的时间
            if let g = o.gaps.first(where: { $0.start <= now + eps && now < $0.end - eps }) {   // 在空洞里：补零到空洞尾
                at = min(end, p.end, at + max(1, Int64(((g.end - now) * rate).rounded())))
                continue
            }
            if o.block == nil, let decoder = o.decoder {
                o.block = try await decoder.next()
                if o.block == nil { o.exhausted = true; continue }
            }
            guard let block = o.block, let origin = o.decoder?.origin else { continue }
            // 解码器一口气读过空洞：从它的第 0 帧起跨过的空洞要扣掉。
            let lag = o.gaps.filter { $0.start >= origin - eps && $0.end <= now + eps }.reduce(0.0) { $0 + $1.end - $1.start }
            let stop = o.gaps.first { $0.start > now + eps }.map { min(p.end, p.start + Int64((($0.start - p.from) * rate).rounded())) } ?? p.end
            let from = Int(((now - lag - block.time) * rate).rounded())
            if block.frames == 0 || from >= block.frames { o.block = nil; continue }
            if from < 0 { at = min(end, p.end, at + Int64(-from)); continue }   // 解出来的从比要的晚处开始：前面补零
            var count = min(Int64(block.frames - from), stop - at)
            if count <= 0 { count = min(Int64(block.frames - from), p.end - at) }
            count = min(count, end - at)
            block.data.withUnsafeBufferPointer { src in
                mix.withUnsafeMutableBufferPointer { dst in
                    p.volume.add(src.baseAddress! + from * ch, to: dst.baseAddress! + Int(at - base) * ch, frames: Int(count),
                                 channels: ch, from: at)
                }
            }
            at += count
            if from + Int(count) >= block.frames { o.block = nil }
        }
    }
}

/// 往写入端送 PCM，记着写到了第几个采样。
private final class PCMOut {
    let spec: PCMWriter
    let receiver: SampleReceiver
    let progress: ProgressGate?
    let total: Int64
    private(set) var written: Int64 = 0

    init(spec: PCMWriter, receiver: SampleReceiver, progress: ProgressGate?, total: Int64) {
        self.spec = spec
        self.receiver = receiver
        self.progress = progress
        self.total = total
    }

    /// `data` 开头的 `frames` 帧接着写。
    func write(_ data: [Float], frames: Int) async throws {
        let sample = try data.withUnsafeBytes { try spec.sample(UnsafeRawBufferPointer(rebasing: $0[..<(frames * spec.bytesPerFrame)]),
                                                                frames: frames, at: written) }
        try await receiver.append(sample)
        written += Int64(frames)
        progress?.reached(CMTime(value: written, timescale: CMTimeScale(spec.spec.rate)))
    }
}

/// 拼 PCM 样本：32 位浮点交错，格式描述自己建。
struct PCMWriter {
    let spec: PCMSpec
    let format: CMAudioFormatDescription
    var bytesPerFrame: Int { 4 * spec.channels }

    init(_ spec: PCMSpec) throws {
        self.spec = spec
        var asbd = AudioStreamBasicDescription(mSampleRate: spec.rate, mFormatID: kAudioFormatLinearPCM,
                                               mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                                               mBytesPerPacket: UInt32(4 * spec.channels), mFramesPerPacket: 1,
                                               mBytesPerFrame: UInt32(4 * spec.channels),
                                               mChannelsPerFrame: UInt32(spec.channels), mBitsPerChannel: 32, mReserved: 0)
        var fd: CMAudioFormatDescription?
        let st = CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0,
                                                magicCookie: nil, extensions: nil, formatDescriptionOut: &fd)
        guard st == noErr, let fd else { throw MediaError.failed("建 PCM 格式失败（\(st)）") }
        format = fd
    }

    /// `frames` 个采样放在成片第 `at` 个采样处。
    func sample(_ bytes: UnsafeRawBufferPointer, frames: Int, at: Int64) throws -> ReadySample {
        let length = frames * bytesPerFrame
        var block: CMBlockBuffer?
        var st = CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: length, blockAllocator: nil,
                                                    customBlockSource: nil, offsetToData: 0, dataLength: length,
                                                    flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        guard st == noErr, let block else { throw MediaError.failed("申请音频缓冲失败（\(st)）") }
        guard let base = bytes.baseAddress else { throw MediaError.failed("音频缓冲是空的") }
        st = CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block, offsetIntoDestination: 0, dataLength: length)
        guard st == noErr else { throw MediaError.failed("填音频缓冲失败（\(st)）") }
        var sb: CMSampleBuffer?
        st = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: frames,
            presentationTimeStamp: CMTime(value: at, timescale: CMTimeScale(spec.rate)), packetDescriptions: nil,
            sampleBufferOut: &sb)
        guard st == noErr, let sb else { throw MediaError.failed("拼音频样本失败（\(st)）") }
        return readySample(sb)
    }
}
