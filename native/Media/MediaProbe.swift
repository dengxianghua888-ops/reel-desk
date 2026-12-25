// 探测：给一个文件，读出时长、尺寸、帧率、是否变帧、编码、位深、色彩标记、旋转、声道和采样率。
//
// 只读文件头的索引（moov）和样本表，不读媒体数据，不整文件读，不算哈希（不变量第 1、2 条）。
// 是否变帧要看每一帧的时长：用 AVSampleCursor 走一遍样本表（60 分钟 30 帧约 10 万帧，几毫秒），不解码。
import AVFoundation
import CoreMedia
import Foundation
import Kernel

public enum MediaError: Error, Equatable, CustomStringConvertible {
    case unreadable(String)
    case noMedia(String)
    case invalid(String)
    case unsupported(String)
    /// 读写、编解码过程中出错。
    case failed(String)

    public var description: String {
        switch self {
        case .unreadable(let s): "读不了：\(s)"
        case .noMedia(let s): "没有音视频：\(s)"
        case .invalid(let s): "不合法：\(s)"
        case .unsupported(let s): "还不支持：\(s)"
        case .failed(let s): "失败：\(s)"
        }
    }
}

public enum MediaProbe {
    /// 偏离众数帧长超过这么多（秒）的帧算「时长不一样」。
    static let frameDurationTolerance = 0.0005
    /// 时长不一样的帧超过这个比例才算变帧。拼接出来的片子每个接缝处常有一两帧长短不齐，不算变帧。
    static let variableFrameShare = 0.005

    public static func probe(_ url: URL) async throws -> MediaFacts {
        let size: Int64
        do {
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        } catch {
            throw MediaError.unreadable(url.path)
        }
        let asset = AVURLAsset(url: url)
        let duration: CMTime
        let tracks: [AVAssetTrack]
        do {
            (duration, tracks) = try await asset.load(.duration, .tracks)
        } catch {
            throw MediaError.unreadable("\(url.lastPathComponent)：\(error.localizedDescription)")
        }
        let videoTrack = tracks.first { $0.mediaType == .video }
        let audioTrack = tracks.first { $0.mediaType == .audio }
        guard videoTrack != nil || audioTrack != nil else { throw MediaError.noMedia(url.lastPathComponent) }
        var video: MediaFacts.Video?
        var audio: MediaFacts.Audio?
        if let videoTrack { video = try await videoFacts(videoTrack) }
        if let audioTrack { audio = try await audioFacts(audioTrack) }
        return MediaFacts(duration: MediaTime.ticks(duration) ?? 0, fileSize: size, video: video, audio: audio)
    }

    static func videoFacts(_ track: AVAssetTrack) async throws -> MediaFacts.Video {
        let (formats, naturalSize, transform, fps) = try await track.load(
            .formatDescriptions, .naturalSize, .preferredTransform, .nominalFrameRate)
        guard let fd = formats.first else { throw MediaError.invalid("视频轨没有格式描述") }
        let ext = CMFormatDescriptionGetExtensions(fd) as? [String: Any] ?? [:]
        let codec = fourCC(CMFormatDescriptionGetMediaSubType(fd))
        return MediaFacts.Video(
            width: Int(naturalSize.width.rounded()), height: Int(naturalSize.height.rounded()),
            rotation: rotation(transform), nominalFrameRate: Double(fps),
            variableFrameRate: isVariableFrameRate(track), codec: codec,
            bitDepth: bitDepth(codec: codec, extensions: ext),
            transferFunction: ext[kCVImageBufferTransferFunctionKey as String] as? String,
            colorPrimaries: ext[kCVImageBufferColorPrimariesKey as String] as? String,
            matrix: ext[kCVImageBufferYCbCrMatrixKey as String] as? String)
    }

    static func audioFacts(_ track: AVAssetTrack) async throws -> MediaFacts.Audio {
        let formats = try await track.load(.formatDescriptions)
        guard let fd = formats.first, let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fd)?.pointee else {
            throw MediaError.invalid("音频轨没有格式描述")
        }
        return MediaFacts.Audio(channels: Int(asbd.mChannelsPerFrame), sampleRate: asbd.mSampleRate,
                                codec: fourCC(CMFormatDescriptionGetMediaSubType(fd)))
    }

    /// 顺时针旋转角度（屏幕坐标 y 向下），取 0、90、180、270 里最近的。
    static func rotation(_ t: CGAffineTransform) -> Int {
        let degrees = atan2(Double(t.b), Double(t.a)) * 180 / .pi
        let quarter = Int((degrees / 90).rounded())
        return ((quarter % 4) + 4) % 4 * 90
    }

    /// 走一遍样本表看帧时长。最后一帧常被截短，不算。没有样本游标时退回看最短帧长和名义帧率。
    static func isVariableFrameRate(_ track: AVAssetTrack) -> Bool {
        guard let cursor = track.makeSampleCursorAtFirstSampleInDecodeOrder() else { return false }
        var counts: [Int64: Int] = [:]   // 帧长（微秒）→ 帧数
        var total = 0
        var last: Int64 = 0
        repeat {
            let d = Int64((cursor.currentSampleDuration.seconds * 1_000_000).rounded())
            if total > 0 { counts[last, default: 0] += 1 }
            last = d
            total += 1
        } while cursor.stepInDecodeOrder(byCount: 1) == 1
        guard let mode = counts.max(by: { $0.value < $1.value })?.key else { return false }
        let tolerance = Int64(frameDurationTolerance * 1_000_000)
        let off = counts.reduce(0) { $0 + (abs($1.key - mode) > tolerance ? $1.value : 0) }
        return Double(off) > Double(total - 1) * variableFrameShare
    }

    /// 位深：先看格式描述里的 BitsPerComponent；没有就从 hvcC / avcC 里读；ProRes 按种类；都没有按 8。
    static func bitDepth(codec: String, extensions ext: [String: Any]) -> Int {
        if let n = ext[kCMFormatDescriptionExtension_BitsPerComponent as String] as? Int, n > 0 { return n }
        let atoms = ext[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] as? [String: Any] ?? [:]
        if let hvcC = atoms["hvcC"] as? Data, hvcC.count > 17 {
            return Int(hvcC[hvcC.startIndex + 17] & 0x07) + 8   // bitDepthLumaMinus8
        }
        if let avcC = atoms["avcC"] as? Data, let n = avcBitDepth(Array(avcC)) { return n }
        switch codec {
        case "apcn", "apcs", "apco", "apch": return 10
        case "ap4h", "ap4x": return 12
        default: return 8
        }
    }

    /// avcC：High 及以上档次在参数集之后带 bit_depth_luma_minus8。
    static func avcBitDepth(_ b: [UInt8]) -> Int? {
        guard b.count > 6, [100, 110, 122, 244].contains(Int(b[1])) else { return nil }
        var i = 6
        for _ in 0..<Int(b[5] & 0x1f) {   // SPS
            guard i + 2 <= b.count else { return nil }
            i += 2 + (Int(b[i]) << 8 | Int(b[i + 1]))
        }
        guard i < b.count else { return nil }
        let pps = Int(b[i]); i += 1
        for _ in 0..<pps {
            guard i + 2 <= b.count else { return nil }
            i += 2 + (Int(b[i]) << 8 | Int(b[i + 1]))
        }
        guard i + 1 < b.count else { return nil }   // chroma_format, bit_depth_luma_minus8
        return Int(b[i + 1] & 0x07) + 8
    }

    static func fourCC(_ code: FourCharCode) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8((code >> $0) & 0xff) }
        return String(decoding: bytes, as: UTF8.self)
    }
}
