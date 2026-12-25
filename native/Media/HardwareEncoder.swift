// 硬件编码：VTCompressionSession 包一层。编好的样本按输出顺序经异步流交出。
// 参数照验证五第 3 项实测最快的一路：关实时、偏速度、不要 B 帧、要求硬件；再关掉码率控制的前瞻（M-3 实测：
// 1080p 10 位从约 340 帧/秒到约 406 帧/秒）。帧最好先缩到会话尺寸（FrameScaler）；大了编码器也会自己缩，但慢得多。
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

final class HardwareEncoder: @unchecked Sendable {
    struct Config: Sendable {
        var codec: CMVideoCodecType
        var width: Int
        var height: Int
        /// HEVC Main10；H.264 只出 8 位 High。
        var tenBit: Bool
        var bitRate: Int
        var keyInterval: Int
        var color: ColorTags
    }

    enum Output: Sendable {
        case frame(ReadySample)
        case dropped
        case failed(OSStatus)
    }

    /// 只有建立会话时收到的格式拒绝才允许换尺寸或编码。
    struct FormatRejection: Error, CustomStringConvertible {
        let configuration: String
        let stage: String
        let status: OSStatus

        var description: String { "\(configuration) 在\(stage)时被硬件编码器拒绝（\(status)）" }
    }

    /// 编好的样本，按输出顺序（没有 B 帧，也就是显示顺序）。每送一帧，这里出一个元素。
    let outputs: AsyncStream<Output>
    private let continuation: AsyncStream<Output>.Continuation
    private let session: VTCompressionSession

    init(_ cfg: Config) throws {
        let (stream, sink) = AsyncStream.makeStream(of: Output.self)
        outputs = stream
        continuation = sink
        let spec = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary
        let source: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: cfg.tenBit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey: cfg.width, kCVPixelBufferHeightKey: cfg.height,
            kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
        ]
        var made: VTCompressionSession?
        let st = VTCompressionSessionCreate(allocator: nil, width: Int32(cfg.width), height: Int32(cfg.height),
                                            codecType: cfg.codec, encoderSpecification: spec,
                                            imageBufferAttributes: source as CFDictionary, compressedDataAllocator: nil,
                                            outputCallback: nil, refcon: nil, compressionSessionOut: &made)
        let description = "\(MediaProbe.fourCC(cfg.codec)) \(cfg.width)×\(cfg.height) \(cfg.tenBit ? 10 : 8) 位"
        func setupError(_ stage: String, _ status: OSStatus) -> any Error {
            switch status {
            case kVTParameterErr, kVTPixelTransferNotSupportedErr, kVTCouldNotFindVideoEncoderErr:
                FormatRejection(configuration: description, stage: stage, status: status)
            default:
                MediaError.failed("\(description) \(stage)失败（\(status)）")
            }
        }
        guard st == noErr, let made else { throw setupError("建立会话", st) }
        var prepared = false
        defer { if !prepared { VTCompressionSessionInvalidate(made) } }
        var props: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: false,
            kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_AverageBitRate: cfg.bitRate,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: cfg.keyInterval,
            kVTCompressionPropertyKey_SuggestedLookAheadFrameCount: 0,
        ]
        if cfg.codec == kCMVideoCodecType_HEVC {
            props[kVTCompressionPropertyKey_ProfileLevel] = cfg.tenBit ? kVTProfileLevel_HEVC_Main10_AutoLevel
                : kVTProfileLevel_HEVC_Main_AutoLevel
        } else {
            props[kVTCompressionPropertyKey_ProfileLevel] = kVTProfileLevel_H264_High_AutoLevel
        }
        if let v = cfg.color.primaries { props[kVTCompressionPropertyKey_ColorPrimaries] = v }
        if let v = cfg.color.transfer { props[kVTCompressionPropertyKey_TransferFunction] = v }
        if let v = cfg.color.matrix { props[kVTCompressionPropertyKey_YCbCrMatrix] = v }
        for (key, value) in props {
            let r = VTSessionSetProperty(made, key: key, value: value as CFTypeRef)
            guard r == noErr else { throw MediaError.failed("\(description) 编码器不支持 \(key)=\(value)（\(r)）") }
        }
        let ready = VTCompressionSessionPrepareToEncodeFrames(made)
        guard ready == noErr else { throw setupError("准备编码", ready) }
        session = made
        prepared = true
    }

    deinit {
        VTCompressionSessionInvalidate(session)
        continuation.finish()
    }

    /// 送一帧（不等编完）。`forceKey` 让这一帧成为关键帧。
    func encode(_ image: CVImageBuffer, pts: CMTime, duration: CMTime, forceKey: Bool = false) throws {
        let props: CFDictionary? = forceKey ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let out = continuation
        let st = VTCompressionSessionEncodeFrame(session, imageBuffer: image, presentationTimeStamp: pts,
                                                 duration: duration, frameProperties: props,
                                                 infoFlagsOut: nil) { status, _, sb in
            if status != noErr {
                out.yield(.failed(status))
            } else if let sb {
                out.yield(.frame(readySample(sb)))
            } else {
                out.yield(.dropped)
            }
        }
        guard st == noErr else { throw MediaError.failed("送帧给编码器失败（\(st)）") }
    }

    /// 送完了：等编码器把手里的帧都交出来，然后关流。
    func finish() {
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        continuation.finish()
    }
}

/// 从编码器的输出流里收下一帧。丢帧、编码失败都报错（成片不能少帧）。
func nextEncoded(_ it: inout AsyncStream<HardwareEncoder.Output>.Iterator) async throws -> ReadySample {
    switch await it.next() {
    case .frame(let s)?: return s
    case .dropped?: throw MediaError.failed("编码器丢了一帧")
    case .failed(let st)?: throw MediaError.failed("编码失败（\(st)）")
    case nil: throw MediaError.failed("编码器提前结束")
    }
}
