// 导出用的小件：样本表（每帧的显示时间、时长、是否关键帧，不读媒体数据）、跨任务传样本、色彩标记。
import AVFoundation
import CoreMedia
import Foundation

/// 可以跨任务传的样本。
public typealias ReadySample = CMReadySampleBuffer<CMSampleBuffer.DynamicContent>

/// 源片视频轨的样本表：AVSampleCursor 走一遍（4K 10 分钟 1.8 万帧几毫秒），纯剪切按它切。
struct SampleTable: Sendable {
    struct Frame: Sendable {
        /// 轨道时间（过了编辑表）。
        let pts: CMTime
        let duration: CMTime
        let sync: Bool
        var end: CMTime { pts + duration }
    }

    /// 解码顺序。
    let frames: [Frame]
    /// 有没有 B 帧（解码顺序 ≠ 显示顺序）。
    let reordered: Bool
    /// 轨道时间 − 媒体时间。直通读出口给的是媒体时间，加上它才对得上。
    let shift: CMTime

    /// 编辑表不是一段 1 倍速时返回 nil（纯剪切不支持）。
    static func load(_ track: AVAssetTrack) async throws -> SampleTable? {
        let edits = try await track.load(.segments).filter { !$0.isEmpty }
        guard edits.count == 1, edits[0].timeMapping.source.duration == edits[0].timeMapping.target.duration,
              let cursor = track.makeSampleCursorAtFirstSampleInDecodeOrder() else { return nil }
        let shift = edits[0].timeMapping.target.start - edits[0].timeMapping.source.start
        var frames: [Frame] = []
        var reordered = false
        repeat {
            if cursor.presentationTimeStamp != cursor.decodeTimeStamp { reordered = true }
            frames.append(Frame(pts: cursor.presentationTimeStamp + shift, duration: cursor.currentSampleDuration,
                                sync: cursor.currentSampleSyncInfo.sampleIsFullSync.boolValue))
        } while cursor.stepInDecodeOrder(byCount: 1) == 1
        return SampleTable(frames: frames, reordered: reordered, shift: shift)
    }

    /// 覆盖时间 t 的那一帧：显示时间 ≤ t 的最后一帧；t 早于第一帧时是第一帧。只对没有 B 帧的表有意义。
    func frameCovering(_ t: CMTime) -> Int {
        var lo = 0, hi = frames.count - 1, found = 0
        while lo <= hi {
            let mid = (lo + hi) / 2
            if frames[mid].pts <= t { found = mid; lo = mid + 1 } else { hi = mid - 1 }
        }
        return found
    }

    /// 下标 i 起（含 i）的第一个关键帧。
    func nextSync(from i: Int) -> Int? {
        frames[min(i, frames.count)...].firstIndex { $0.sync }
    }
}

/// 把刚建好的样本包成 ReadySample，调用方之后不再碰原对象。
///
/// 回调参数（比如 VideoToolbox 交出的编码样本）在并发检查里算「任务隔离」，不能直接交给 `sending` 参数；
/// 这里经一个引用句柄转一手，拿到和调用方无关的新引用。引用计数正好平衡（passRetained / takeRetainedValue）。
func readySample(_ sb: CMSampleBuffer) -> ReadySample {
    let bits = Int(bitPattern: Unmanaged.passRetained(sb).toOpaque())
    let fresh = Unmanaged<CMSampleBuffer>.fromOpaque(UnsafeRawPointer(bitPattern: bits)!).takeRetainedValue()
    return ReadySample(unsafeBuffer: fresh)
}

/// 换时间戳，不拷数据。导出只处理没有 B 帧的流，解码时间等于显示时间。
func retimed(_ s: ReadySample, pts: CMTime, duration: CMTime) throws -> ReadySample {
    try s.withUnsafeSampleBuffer { sb in
        var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: pts, decodeTimeStamp: pts)
        var out: CMSampleBuffer?
        let st = CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: sb, sampleTimingEntryCount: 1,
                                                       sampleTimingArray: &timing, sampleBufferOut: &out)
        guard st == noErr, let out else { throw MediaError.failed("改时间戳失败（\(st)）") }
        return readySample(out)
    }
}

/// 样本是不是关键帧（没有 NotSync 标记）。
func isSync(_ s: ReadySample) -> Bool {
    s.withUnsafeSampleBuffer { sb in
        guard let list = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]],
              let first = list.first else { return true }
        return !((first[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false)
    }
}

/// 视频格式描述里的三项色彩标记（CoreVideo 原字符串），重编码时照抄给编码器。
struct ColorTags: Sendable, Equatable {
    var primaries: String?
    var transfer: String?
    var matrix: String?

    init(_ fd: CMFormatDescription?) {
        let ext = fd.flatMap { CMFormatDescriptionGetExtensions($0) as? [String: Any] } ?? [:]
        primaries = ext[kCMFormatDescriptionExtension_ColorPrimaries as String] as? String
        transfer = ext[kCMFormatDescriptionExtension_TransferFunction as String] as? String
        matrix = ext[kCMFormatDescriptionExtension_YCbCrMatrix as String] as? String
    }
}

/// 交给一个子任务独占使用的对象（写入端的一路输入）。建好后只有那个子任务碰它。
struct Handoff<T>: @unchecked Sendable {
    let value: T
}

/// 解码读出口的像素格式：4:2:0 双平面，10 位或 8 位，带 IOSurface（给硬件编码器）。
func decodeSettings(tenBit: Bool) -> [String: Any] {
    [kCVPixelBufferPixelFormatTypeKey as String:
        tenBit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
     kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
}
