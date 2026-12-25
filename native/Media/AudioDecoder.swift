// 解一段源片的音频，按固定大小交出 PCM。导出的声音只走这里（ExportAudio.swift 的 TrackPCM），系统读出口直接要 PCM
// 的那条不留。
//
// 为什么自己解：系统读出口直接给 PCM 时，每次交的块大小随读的快慢变，AAC 解出来的值在一两千个采样里差几个最低位
// （约 −140 dB；同一段解 12 次有 9 次和第一次不一样），同一棵树导两次不逐字节一样。这里读出口只给原样的包，压缩的一个包
// 一个包、PCM 的每 1024 帧一块喂给 AVAudioConverter，每次固定取 1024 帧，采样率、声道（多的混下来）、32 位浮点交错
// 都在这一个转换器里换。喂多少、取多少都和读的快慢无关，解出来每次一样。
//
// 时间：读出口在样本缓冲的 TrimDurationAtStart 里标出解码后要裁掉的帧（AAC 的起始延迟、从中间开读的预滚都在里面），
// 第一个有留下来的采样的缓冲，它的输出时间就是第 (前面的帧 + 裁掉的帧) 帧的时间，由此推出解出来第 0 帧的时间 `origin`。
// 开头裁掉的帧这里不丢，对位时按时间跳过；末尾按最后一个缓冲的输出时长裁（最后一个包凑整补的帧）。之后一块接一块：
// 和系统读出口一样，一口气读过源片时间戳上的空洞（ExportAudio 按空洞扣）。
import AVFoundation
import CoreMedia
import Foundation

/// 一块 PCM：起点时间（秒）和交错的浮点采样。
struct PCMBlock {
    let time: Double
    let data: [Float]
    let frames: Int
}

final class AudioDecoder {
    private static let block: AVAudioFrameCount = 1024
    private let reader: AVAssetReader
    private let provider: AVAssetReaderOutput.Provider<ReadySample>
    private let input: AVAudioFormat
    private let converter: AVAudioConverter
    private let out: AVAudioPCMBuffer
    private let rate: Double
    private let channels: Int
    /// 排着队等喂的输入，和一共多少帧（按源片的采样率）。
    private var queue: [AVAudioBuffer] = []
    private var queued = 0
    /// PCM 素材还没凑够一块的字节。
    private var rest = Data()
    private var drained = false
    /// 已经从读出口拿到的帧数（按源片的采样率）。
    private var read = 0
    /// 末尾裁到第几帧为止（按源片的采样率；到最新读到的缓冲留下来的末尾）。
    private var limit: Int?
    /// 解出来第 0 帧在源片上的时间（秒）。
    private(set) var origin: Double?
    private var emitted: Int64 = 0

    /// 源片音轨 [from, to)（秒）解成 `spec` 的格式。
    init(_ track: AVAssetTrack, of asset: AVAsset, from: Double, to: Double, spec: PCMSpec) async throws {
        guard let fd = try await track.load(.formatDescriptions).first else { throw MediaError.invalid("音轨没有格式描述") }
        input = AVAudioFormat(cmAudioFormatDescription: fd)
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: spec.rate,
                                         channels: AVAudioChannelCount(spec.channels), interleaved: true),
              let converter = AVAudioConverter(from: input, to: format),
              let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: Self.block) else {
            throw MediaError.unsupported("解不了这种音频：\(input)")
        }
        guard input.streamDescription.pointee.mFormatID == kAudioFormatLinearPCM || input.streamDescription.pointee.mFramesPerPacket > 0
        else { throw MediaError.unsupported("每个包帧数不固定的音频不支持：\(input)") }
        converter.downmix = true
        (self.converter, self.out, rate, channels) = (converter, out, spec.rate, spec.channels)
        reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: CMTime(seconds: from, preferredTimescale: 705_600_000),
                                       end: CMTime(seconds: to, preferredTimescale: 705_600_000))
        provider = reader.outputProvider(for: AVAssetReaderTrackOutput(track: track, outputSettings: nil))
        try reader.start()
    }

    deinit { reader.cancelReading() }

    /// 下一块，1024 帧（最后一块可能不满）；解完了返回 nil。
    func next() async throws -> PCMBlock? {
        // 先备够输入（够出一块再多三个包），转换器要输入时不碰上「暂时没有」；万一碰上了（出了 0 帧）就再多备一个包。
        // 备多少只看已经排了多少帧，和读的快慢无关，所以每块出多少帧每次一样。
        let perPacket = max(Int(Self.block), Int(input.streamDescription.pointee.mFramesPerPacket))
        var need = Int((Double(Self.block) * input.sampleRate / rate).rounded(.up)) + 3 * perPacket
        var n = 0
        while n == 0 {
            while !drained, queued < need {
                guard let sample = try await provider.next() else {
                    drained = true
                    if !rest.isEmpty { try enqueuePCM(rest.count / bytesPerFrame) }
                    break
                }
                try sample.withUnsafeSampleBuffer { try take($0) }
            }
            out.frameLength = 0
            var error: NSError?
            let status = converter.convert(to: out, error: &error) { [self] _, state in
                guard !queue.isEmpty else { state.pointee = drained ? .endOfStream : .noDataNow; return nil }
                let b = queue.removeFirst()
                queued -= frames(b)
                state.pointee = .haveData
                return b
            }
            guard status != .error else { throw MediaError.failed("解音频失败：\(error?.localizedDescription ?? "转换器出错")") }
            n = Int(out.frameLength)
            if n == 0, drained { return nil }
            need += perPacket
        }
        if let limit { n = min(n, Int((Double(limit) * rate / input.sampleRate).rounded()) - Int(emitted)) }
        guard n > 0, let origin, let data = out.floatChannelData?[0] else { return nil }
        defer { emitted += Int64(n) }
        return PCMBlock(time: origin + Double(emitted) / rate, data: Array(UnsafeBufferPointer(start: data, count: n * channels)),
                        frames: n)
    }

    private var usesPCMBuffer: Bool {
        switch input.streamDescription.pointee.mFormatID {
        case kAudioFormatLinearPCM, kAudioFormatALaw, kAudioFormatULaw: true
        default: false
        }
    }
    private var bytesPerFrame: Int { Int(input.streamDescription.pointee.mBytesPerFrame) }

    private func frames(_ b: AVAudioBuffer) -> Int {
        if let p = b as? AVAudioPCMBuffer { return Int(p.frameLength) }
        return Int((b as? AVAudioCompressedBuffer)?.packetCount ?? 0) * Int(input.streamDescription.pointee.mFramesPerPacket)
    }

    /// 读出口给的一个样本缓冲：记下时间，拆成包（PCM 的攒成 1024 帧一块）排队。
    private func take(_ sb: CMSampleBuffer) throws {
        let count = CMSampleBufferGetNumSamples(sb)
        guard count > 0 else { return }   // 读到尾、编辑边界上的空标记
        let frames = usesPCMBuffer ? count : count * Int(input.streamDescription.pointee.mFramesPerPacket)
        let trim = (CMGetAttachment(sb, key: kCMSampleBufferAttachmentKey_TrimDurationAtStart, attachmentModeOut: nil) as? NSDictionary)
            .map { Int((CMTimeMakeFromDictionary($0).seconds * input.sampleRate).rounded()) } ?? 0
        if origin == nil, trim < frames {
            origin = CMSampleBufferGetOutputPresentationTimeStamp(sb).seconds - Double(read + trim) / input.sampleRate
        }
        // 这个缓冲留下来的到哪儿为止：最后一个包不满一包、TrimDurationAtEnd 都算在输出时长里。最后一个缓冲的就是末尾
        // （中间的缓冲解码时总还有三个包没喂，碰不到它）。
        let kept = CMSampleBufferGetOutputDuration(sb)
        limit = read + trim + (kept.isNumeric ? Int((kept.seconds * input.sampleRate).rounded()) : frames - trim)
        read += frames
        guard let data = CMSampleBufferGetDataBuffer(sb) else { return }
        // AVFAudio 也用 PCM 缓冲承载每帧定长的 A-law 和 μ-law，转换器按输入格式解码。
        if usesPCMBuffer {
            guard input.isInterleaved || input.channelCount == 1 else { throw MediaError.unsupported("不支持分声道存放的 PCM 音轨") }
            var bytes = [UInt8](repeating: 0, count: CMBlockBufferGetDataLength(data))
            _ = CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: bytes.count, destination: &bytes)
            rest.append(contentsOf: bytes)
            while rest.count >= Int(Self.block) * bytesPerFrame { try enqueuePCM(Int(Self.block)) }
            return
        }
        var descriptions: UnsafePointer<AudioStreamPacketDescription>?
        let status = CMSampleBufferGetAudioStreamPacketDescriptionsPtr(sb, packetDescriptionsPointerOut: &descriptions, sizeOut: nil)
        // 固定包长的压缩格式可以省略包描述，包在缓冲里按格式给出的大小连续排列。
        let fixedBytes = input.streamDescription.pointee.mBytesPerPacket
        guard status == noErr, descriptions != nil || fixedBytes > 0 else {
            throw MediaError.unsupported("音频包没有有效的包描述或固定包长：\(input)")
        }
        for i in 0..<count {
            let d = descriptions?[i] ?? AudioStreamPacketDescription(mStartOffset: Int64(i) * Int64(fixedBytes),
                                                                     mVariableFramesInPacket: 0, mDataByteSize: fixedBytes)
            let p = AVAudioCompressedBuffer(format: input, packetCapacity: 1, maximumPacketSize: Int(d.mDataByteSize))
            let copied = CMBlockBufferCopyDataBytes(data, atOffset: Int(d.mStartOffset), dataLength: Int(d.mDataByteSize), destination: p.data)
            guard copied == noErr else { throw MediaError.failed("读音频包失败（\(copied)）") }
            p.packetDescriptions?[0] = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: d.mVariableFramesInPacket,
                                                                    mDataByteSize: d.mDataByteSize)
            (p.packetCount, p.byteLength) = (1, d.mDataByteSize)
            queue.append(p)
            queued += Int(input.streamDescription.pointee.mFramesPerPacket)
        }
    }

    /// 攒着的 PCM 字节里拿出 `n` 帧排队。
    private func enqueuePCM(_ n: Int) throws {
        guard let b = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: AVAudioFrameCount(n)),
              let dst = b.audioBufferList.pointee.mBuffers.mData else { throw MediaError.unsupported("PCM 音轨的格式不认识：\(input)") }
        rest.withUnsafeBytes { dst.copyMemory(from: $0.baseAddress!, byteCount: n * bytesPerFrame) }
        rest.removeFirst(n * bytesPerFrame)
        b.frameLength = AVAudioFrameCount(n)
        queue.append(b)
        queued += n
    }
}
