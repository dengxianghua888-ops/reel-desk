// 导出计划：时间线能不能纯剪切（码流直通，只把切点到下一个关键帧之间的几帧重编），不能就说清原因、走重编码。
//
// 纯剪切的条件（验证五第 1 项的做法能成立的范围）：只有一条轨道；片段从 0 开始首尾相接、没有空档；
// 每个片段都有画面；源片是 H.264（8 位）或 HEVC（8/10 位）、没有 B 帧、编辑表是一段 1 倍速；
// 各片段的编码、尺寸、位深、旋转一致；画面不用合成器摆（RenderLayout 走单轨直读）。
import AVFoundation
import CoreMedia
import Foundation
import Kernel

/// 纯剪切的一段：源片 [start, end) 放到成片 offset 处。
struct CutPiece: Sendable {
    let source: SourceMedia
    let table: SampleTable
    let start: CMTime
    let end: CMTime
    let offset: CMTime
    /// 要重编的帧（切点所在帧到下一个关键帧之前），可能为空。
    let head: Range<Int>
    /// 直通的帧。
    let body: Range<Int>

    /// 源片第 i 帧在成片上的时间和时长（段尾截到 end）。每段第一帧从 start 开始显示：start 落在帧中间时截掉前半，
    /// start 早于这一帧时（源片开头有空编辑）把它提前，成片里不留空档。和系统解码读出口对段起点的处理一致。
    func outTiming(_ i: Int) -> (pts: CMTime, duration: CMTime) {
        let f = table.frames[i]
        let from = i == head.lowerBound ? start : max(f.pts, start)
        let to = min(f.end, end)
        return (offset + (from - start), to - from)
    }
}

/// 纯剪切时各段共同的视频格式。
struct CutFormat: Sendable {
    let codec: CMVideoCodecType
    let width: Int
    let height: Int
    let tenBit: Bool
    let transform: CGAffineTransform
    let hint: CMFormatDescription
    let color: ColorTags
    /// 重编段头用的码率：源片码率的 1.5 倍，至少 4 Mbps。
    let headBitRate: Int
    /// H.264 成片使用同一套解码参数。avcC 包含 SPS、PPS 和 NAL 长度字段的字节数。
    let avcConfig: Data?

    var headEncoderConfig: HardwareEncoder.Config {
        .init(codec: codec, width: width, height: height, tenBit: tenBit, bitRate: headBitRate,
              keyInterval: 100_000, color: color)
    }

    func matches(_ o: CutFormat) -> Bool {
        codec == o.codec && width == o.width && height == o.height && tenBit == o.tenBit && transform == o.transform
    }

    static func avcConfig(_ fd: CMFormatDescription?) -> Data? {
        guard let fd, CMFormatDescriptionGetMediaSubType(fd) == kCMVideoCodecType_H264 else { return nil }
        let ext = CMFormatDescriptionGetExtensions(fd) as? [String: Any]
        let atoms = ext?[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] as? [String: Any]
        guard let record = atoms?["avcC"] as? Data, !record.isEmpty else { return nil }
        return record
    }
}

/// 重编码：优先 HEVC（源片 10 位出 Main10），GPU 先缩到成片尺寸再送编码器。
struct TranscodeSpec: Sendable {
    var codec = kCMVideoCodecType_HEVC
    var width: Int
    var height: Int
    var tenBit: Bool
    let color: ColorTags
    let bitRate: Int
    var transform: CGAffineTransform
    /// 读出口不出帧的时间段（单轨直读的画面空档），补黑场，一段一帧。走合成器时为空：空档的黑场、标题都由合成器出。
    let gaps: [CMTimeRange]
    /// 走合成器时的帧间隔：成片每个格点一帧。
    var grid: CMTime? = nil

    var encoderConfig: HardwareEncoder.Config {
        .init(codec: codec, width: width, height: height, tenBit: tenBit, bitRate: bitRate, keyInterval: 60, color: color)
    }

    /// 按画面怎么出（`layout`）定；没有画面返回 nil（只写声音）。`gaps` 是单轨直读时的画面空档。
    init?(_ layout: RenderLayout, options: ExportOptions, gaps: [CMTimeRange]) {
        guard layout.hasVideo else { return nil }
        let (w, h) = ExportPlanner.fit(Int(layout.frame.width.rounded()), Int(layout.frame.height.rounded()),
                                       long: options.maxLongSide, short: options.maxShortSide)
        self.init(width: w, height: h, tenBit: layout.tenBit, color: layout.composed ? layout.canvasColor : layout.color,
                  bitRate: options.videoBitRate,
                  transform: layout.transform, gaps: layout.composed ? [] : gaps, grid: layout.composed ? layout.frameDuration : nil)
    }

    init(width: Int, height: Int, tenBit: Bool, color: ColorTags, bitRate: Int, transform: CGAffineTransform,
         gaps: [CMTimeRange], grid: CMTime? = nil) {
        (self.width, self.height, self.tenBit, self.color, self.bitRate) = (width, height, tenBit, color, bitRate)
        (self.transform, self.gaps, self.grid) = (transform, gaps, grid)
    }
}

/// 仅在编码会话拒绝格式时使用。成片的尺寸可变，工程和合成描述始终不变。
struct TranscodeRetry {
    let original: TranscodeSpec
    let options: ExportOptions

    func next(after spec: TranscodeSpec) -> TranscodeSpec? {
        guard spec.codec == kCMVideoCodecType_HEVC else { return nil }
        if spec.width == original.width, spec.height == original.height {
            let landscape = spec.width >= spec.height
            // 试一个 16 像素对齐的尺寸。只接受编码器实际能建立会话的候选。
            func align(_ size: Int, cap: Int) -> Int {
                min((size + 15) / 16, cap / 16) * 16
            }
            let w = align(spec.width, cap: landscape ? options.maxLongSide : options.maxShortSide)
            let h = align(spec.height, cap: landscape ? options.maxShortSide : options.maxLongSide)
            if w > 0, h > 0, (w != spec.width || h != spec.height) {
                var aligned = spec
                (aligned.width, aligned.height) = (w, h)
                // 抵消编码尺寸变化造成的拉伸，保留原来的显示几何和旋转。
                aligned.transform = CGAffineTransform(scaleX: CGFloat(spec.width) / CGFloat(w),
                                                      y: CGFloat(spec.height) / CGFloat(h)).concatenating(spec.transform)
                return aligned
            }
        }
        var fallback = original
        fallback.codec = kCMVideoCodecType_H264
        fallback.tenBit = false
        return fallback
    }
}

enum ExportRoute: Sendable {
    case cut(CutFormat, [CutPiece])
    /// spec 为 nil：时间线上没有画面，只写音频。note：为什么没走纯剪切。
    case transcode(TranscodeSpec?, note: String?, useCache: Bool)
}

extension Document {
    /// 仅凭登记信息区分静图。未登记的引用仍由调用方原有的素材解析路径处理。
    func isStillAsset(_ id: String) -> Bool { assets[id]?.media.still == true }
}

enum ExportPlanner {
    static func route(_ doc: Document, timeline: ComposedTimeline, options: ExportOptions,
                      source: (String) async throws -> SourceMedia) async throws -> ExportRoute {
        var note: String?
        var useCache = true
        if options.mode != .transcode {
            switch try await cutPlan(doc, source: source) {
            case .ok(let format, let pieces): return .cut(format, pieces)
            case .no(let why, let reuse):
                if options.mode == .passthrough { throw MediaError.unsupported("纯剪切：\(why)") }
                note = reuse ? why : "\(why)，改用整段重编码"
                useCache = reuse
            }
        }
        return transcode(timeline, options: options, note: note, useCache: useCache)
    }

    static func transcode(_ timeline: ComposedTimeline, options: ExportOptions, note: String?, useCache: Bool) -> ExportRoute {
        let gaps = uncovered(timeline.videoRanges, until: MediaTime.cmTime(timeline.duration))
        return .transcode(TranscodeSpec(timeline.layout, options: options, gaps: gaps), note: note, useCache: useCache)
    }

    enum CutCheck {
        case ok(CutFormat, [CutPiece])
        case no(String, useCache: Bool = true)
    }

    /// 文字和登记为静图的片段都需要绘制；在组装或查源文件的码流之前就能说明原因。
    static func compositionReason(_ doc: Document) -> String? {
        for track in doc.tracks {
            for clip in track.clips {
                if !clip.isMedia { return "有文字片段（\(clip.id)），要把字画进画面" }
                if doc.isStillAsset(clip.asset) { return "有静图片段（\(clip.id)），要把静图合成到画面" }
            }
        }
        return nil
    }

    static func cutPlan(_ doc: Document, source: (String) async throws -> SourceMedia) async throws -> CutCheck {
        if let reason = compositionReason(doc) { return .no(reason) }
        let tracks = doc.tracks.filter { !$0.mediaClips.isEmpty }
        guard tracks.count == 1 else { return .no("有 \(tracks.count) 条轨道，要合成画面") }
        var format: CutFormat?
        var tables: [URL: SampleTable] = [:]
        var pieces: [CutPiece] = []
        var at: Ticks = 0
        for clip in tracks[0].mediaClips.sorted(by: { $0.start < $1.start }) {
            guard clip.start == at else { return .no("时间线在 \(MediaTime.seconds(at)) 秒处有空档") }
            guard !clip.alwaysTransparent else { return .no("片段 \(clip.id) 不透明度为 0，不出画") }
            at = clip.end
            let src = try await source(clip.asset)
            guard let video = src.video else { return .no("片段 \(clip.id) 没有画面") }
            let this: CutFormat
            switch try await cutFormat(video) {
            case .success(let f): this = f
            case .failure(let why): return .no("片段 \(clip.id)：\(why.text)")
            }
            if let format, !format.matches(this) { return .no("片段 \(clip.id) 的编码、尺寸或旋转和前面的不一样") }
            if this.codec == kCMVideoCodecType_H264 {
                guard let config = this.avcConfig else {
                    return .no("片段 \(clip.id) 缺少 H.264 参数集", useCache: false)
                }
                if let format, format.avcConfig != config {
                    return .no("片段 \(clip.id) 的 H.264 参数集和前面的不一致", useCache: false)
                }
            }
            if format == nil { format = this }
            if tables[src.url] == nil { tables[src.url] = try await SampleTable.load(video) }
            guard let table = tables[src.url] else { return .no("片段 \(clip.id) 的源片编辑表不是一段 1 倍速") }
            guard !table.reordered else { return .no("片段 \(clip.id) 的源片有 B 帧") }
            guard let piece = plan(table, source: src, from: MediaTime.cmTime(clip.sourceIn),
                                   to: MediaTime.cmTime(clip.sourceOut), at: MediaTime.cmTime(clip.start)) else {
                return .no("片段 \(clip.id) 里没有一帧")
            }
            pieces.append(piece)
        }
        guard let format else { return .no("时间线是空的") }
        let end = doc.tracks.map(\.end).max() ?? 0
        guard at == end else { return .no("时间线 \(MediaTime.seconds(at)) 秒之后没有画面") }
        // 要走合成器的（片段摆过、有蒙版或模糊、大小和画布不一样）也画不了。和组装用同一处判断（RenderLayout.plan），导出选路和后台
        // 渲染器（SegmentRenderer 按它定要不要渲）都经过这里。
        if try await RenderLayout.plan(doc, source: source).composed {
            return .no("片段的画面要按画布摆（位置、缩放、旋转、不透明度、蒙版、模糊、转场、LUT，或者尺寸和画布不一样）")
        }
        return .ok(format, pieces)
    }

    struct Why: Error { let text: String }

    static func cutFormat(_ video: AVAssetTrack) async throws -> Result<CutFormat, Why> {
        let (formats, transform, rate) = try await video.load(.formatDescriptions, .preferredTransform, .estimatedDataRate)
        guard formats.count == 1, let fd = formats.first else { return .failure(Why(text: "视频轨有 \(formats.count) 种格式")) }
        let codec = CMFormatDescriptionGetMediaSubType(fd)
        let name = MediaProbe.fourCC(codec)
        let ext = CMFormatDescriptionGetExtensions(fd) as? [String: Any] ?? [:]
        let depth = MediaProbe.bitDepth(codec: name, extensions: ext)
        switch codec {
        case kCMVideoCodecType_H264 where depth == 8: break
        case kCMVideoCodecType_HEVC where depth <= 10: break
        default: return .failure(Why(text: "编码 \(name)（\(depth) 位）不能直通"))
        }
        let dims = CMVideoFormatDescriptionGetDimensions(fd)
        return .success(CutFormat(codec: codec,
                                  width: Int(dims.width), height: Int(dims.height), tenBit: depth > 8,
                                  transform: transform, hint: fd, color: ColorTags(fd),
                                  headBitRate: max(Int(Double(rate) * 1.5), 4_000_000),
                                  avcConfig: CutFormat.avcConfig(fd)))
    }

    /// 一段的帧计划：覆盖起点的那一帧不是关键帧，就从它重编到下一个关键帧之前；其余直通。
    /// 没有 B 帧，所以段尾可以停在任意帧上。
    static func plan(_ table: SampleTable, source: SourceMedia, from a: CMTime, to b: CMTime, at offset: CMTime) -> CutPiece? {
        let frames = table.frames
        guard !frames.isEmpty else { return nil }
        let first = table.frameCovering(a)
        var end = first
        while end < frames.count, frames[end].pts < b { end += 1 }
        guard end > first else { return nil }
        let key = frames[first].sync ? first : min(table.nextSync(from: first + 1) ?? end, end)
        return CutPiece(source: source, table: table, start: a, end: b, offset: offset,
                        head: first..<key, body: key..<end)
    }

    /// 缩进 long × short 的框里（横竖都行），保持比例，不放大，取偶数。
    static func fit(_ w: Int, _ h: Int, long: Int, short: Int) -> (Int, Int) {
        guard w > 0, h > 0 else { return (2, 2) }
        let s = min(1, Double(long) / Double(max(w, h)), Double(short) / Double(min(w, h)))
        func even(_ x: Double) -> Int { max(2, Int((x / 2).rounded()) * 2) }
        return (even(Double(w) * s), even(Double(h) * s))
    }

    /// [0, end) 里没被任何区间盖住的部分。
    static func uncovered(_ ranges: [CMTimeRange], until end: CMTime) -> [CMTimeRange] {
        var gaps: [CMTimeRange] = []
        var at = CMTime.zero
        for r in ranges.sorted(by: { $0.start < $1.start }) {
            if r.start > at { gaps.append(CMTimeRange(start: at, end: r.start)) }
            at = max(at, r.end)
        }
        if at < end { gaps.append(CMTimeRange(start: at, end: end)) }
        return gaps
    }
}
