// 渲染缓存的段怎么渲、怎么拼。
//
// - 格式：段按整条时间线的重编码规格渲（尺寸、位深、色彩、码率、旋转），画面怎么出（要不要视频合成、画面大小、合成帧率）
//   也照整条时间线，所以单独渲的一段和整条渲时那一截是同一种画面。格式进缓存键。
// - 段的真起止挪到整条渲时出帧的地方（FrameClock）：拼出来和整条渲一帧不多、一帧不少。缓存键里的配方按真起止实际渲的
//   区间算（挪出名义段的部分，和它相交的片段、标题也在里面），长度核对也按真长度。
// - 单独渲一段（后台）：从文档里截出这一段（和真起止相交的片段截进来、挪到从 0 开始），只组装这一小段，不建整条合成；
//   第一帧强制 IDR，最后一帧截到真终点。写进缓存的 .partial，写完 fsync 再改名。
// - 导出拼段：先排方案，只看缓存文件在不在，不打开：在的记键、真起点和长度，不在的连续几段合成一个要渲的区间
//   （用整条合成的那一截一口气渲，也是第一帧 IDR、截到尾）。再按顺序走：拷到命中的那一段时才打开、核对（第一帧是
//   关键帧、帧首尾相接、盖满整段），把码流原样拷过去、换成时间线时间，拷完就放，同一时刻最多开着一段，内存不随
//   成片长度涨；打开或核对时才发现坏了，删掉它，当场渲这一段。一段都没命中就和不带缓存时一样整条渲。
//   导出不往缓存里写：缓存里每个文件都是单独渲的。转场窗口里的段（blended）不查缓存，和没命中的一样当场渲（用整条
//   合成，窗口里两片都在）。
import AVFoundation
import CoreMedia
import Foundation
import Kernel

/// 段的输出格式。
struct SegmentFormat: Sendable, Equatable {
    let width: Int
    let height: Int
    let tenBit: Bool
    let color: ColorTags
    let bitRate: Int
    let transform: CGAffineTransform
    let layout: RenderLayout

    init(spec: TranscodeSpec, layout: RenderLayout) {
        (width, height, tenBit, color, bitRate, transform) = (spec.width, spec.height, spec.tenBit, spec.color, spec.bitRate,
                                                               spec.transform)
        self.layout = layout
    }

    /// 编码器的固定设置（HEVC、关键帧间隔 60）也写进来：改了它们要换版本号，旧缓存不再命中。走合成器的还带合成器的
    /// 版本和出画色彩：合成器的画法改了就加一。
    var fingerprint: String {
        let t = transform, c = layout.canvasColor
        let composed = layout.composed
            ? "canvas=\(Self.compositorVersion),\(c.primaries ?? "-"),\(c.transfer ?? "-"),\(c.matrix ?? "-")" : "comp=false"
        return "hevc;gop=60;\(width)x\(height);ten=\(tenBit);\(color.primaries ?? "-"),\(color.transfer ?? "-"),"
            + "\(color.matrix ?? "-");br=\(bitRate);tf=\(t.a),\(t.b),\(t.c),\(t.d),\(t.tx),\(t.ty);"
            + "\(composed);rs=\(layout.renderSize.width)x\(layout.renderSize.height);"
            + "fd=\(layout.frameDuration.value)/\(layout.frameDuration.timescale)"
    }

    /// 合成器（Compositor.swift）画法的版本。加 LUT、转场没有改原来那些层的画法（套了 LUT 的段配方里有 LUT，和以前
    /// 不套的键不同；转场窗口里的段不进缓存），不用变。
    static let compositorVersion = 1

    /// 方案里每一段的真起止和缓存键（一帧不出的段也在，isEmpty，没有键；转场窗口里的段也没有键）。键 = 格式 + 实际渲的区间的配方 + 真长度：
    /// 配方一律按截文档的区间（真起止取整到 flick）算，和它相交的片段、标题都在里面；这个区间正好是名义段时直接用段的配方
    /// （同一个算法）。`memo` 记片段编码，可以跨多次调用留着。
    func slots(_ segs: [RenderSegment], clock: FrameClock, in doc: Document, memo: inout RecipeMemo) -> [SegmentSlot] {
        memo.assets = [:]   // 素材按 id 记，只在这一次里算数
        return segs.map { seg in
            let a = clock.next(seg.start), b = clock.next(seg.end)
            var slot = SegmentSlot(segment: seg, start: a, end: b, key: "")
            guard !slot.isEmpty, !seg.blended else { return slot }
            let (from, to) = slot.span
            let recipe = from == seg.start && to == seg.end
                ? seg.recipe : SegmentPlan.sha256(SegmentPlan.text(from, to, doc, &memo))
            let length = slot.length
            slot.key = SegmentPlan.sha256(fingerprint + "|" + recipe + "|\(length.value)/\(length.timescale)")
            return slot
        }
    }

    /// `gaps`：单轨直读时这一截的画面空档（走合成器时不用）。
    func spec(gaps: [CMTimeRange]) -> TranscodeSpec {
        TranscodeSpec(width: width, height: height, tenBit: tenBit, color: color, bitRate: bitRate, transform: transform,
                      gaps: layout.composed ? [] : gaps, grid: layout.composed ? layout.frameDuration : nil)
    }

    /// 不建合成，按文档和各素材的信息算（后台用）：画面怎么出和组装同一处判断（RenderLayout.plan），规格和导出同一个算法
    /// （TranscodeSpec.init）。时间线上没有画面返回 nil。
    static func derive(_ doc: Document, options: ExportOptions,
                       source: (String) async throws -> SourceMedia) async throws -> SegmentFormat? {
        let layout = try await RenderLayout.plan(doc, source: source)
        return TranscodeSpec(layout, options: options, gaps: []).map { SegmentFormat(spec: $0, layout: layout) }
    }
}

/// 一段在成片里的真起止（时间线时间）和缓存键。真起止相同（这一段一帧也不出）时不渲、不拼。转场窗口里的段没有键，
/// 不进缓存（`cacheable` 为假）。
struct SegmentSlot: Sendable {
    let segment: RenderSegment
    let start: CMTime
    let end: CMTime
    var key: String
    var length: CMTime { end - start }
    var isEmpty: Bool { end <= start }
    var cacheable: Bool { !isEmpty && !segment.blended }
    /// 截文档用的 flick 区间：格点不一定是整 flick，起点向下、终点向上取整，截出来的合成盖满真起止。
    var span: (from: Ticks, to: Ticks) {
        (CMTimeConvertScale(start, timescale: MediaTime.timescale, method: .roundTowardNegativeInfinity).value,
         CMTimeConvertScale(end, timescale: MediaTime.timescale, method: .roundTowardPositiveInfinity).value)
    }
}

/// 从文档里截出 [a, b)：和它相交的片段截到段里、挪到从 0 开始（只改入出点和起点），素材登记照抄（套的 LUT 也带上），
/// 轨道先后不变。片段上的转场去掉：只截窗口外的段（窗口里的不进缓存），转场在这一截里不起作用，留着反倒会在截出来的
/// 开头变成淡入。
func excerpt(_ doc: Document, from a: Ticks, to b: Ticks) throws -> Document {
    var out = Document()
    var used: Set<String> = []
    var placed: [(track: String, clips: [Clip])] = []
    for t in doc.tracks {
        let clips = SegmentPlan.overlapping(t.clips, a, b).map { c -> Clip in
            let s = max(c.start, a), e = min(c.end, b)
            var x = c   // 别的字段（标题、以后加的属性）原样带上；标题的入点也照算，和配方里的 in 一致
            x.sourceIn = c.sourceIn + (s - c.start)
            x.sourceOut = c.sourceIn + (e - c.start)
            x.start = s - a
            x.transition = nil
            return x
        }
        guard !clips.isEmpty else { continue }
        for c in clips { c.forEachAsset { used.insert($0) } }
        placed.append((t.id, clips))
    }
    try Diff(addedAssets: used.sorted().compactMap { doc.assets[$0] }).apply(to: &out)
    for p in placed {
        try Diff(addedTrack: p.track, added: p.clips.map { Placed(track: p.track, clip: $0) }).apply(to: &out)
    }
    return out
}

/// 单独渲一段进缓存。`interrupt` 每交出一帧问一次，真就停下（抛 CancellationError），删掉写了一半的文件。
/// 截出来的文档从真起点起：合成路线的真起点是格点，截出来的合成网格和整条的对得上。
func renderSegment(_ slot: SegmentSlot, of doc: Document, format: SegmentFormat, cache: RenderCache,
                   builder: CompositionBuilder, interrupt: @escaping @Sendable () -> Bool) async throws {
    let key = slot.key
    let (from, to) = slot.span
    // 这一截可能哪条轨都没有片段（空档）：合成按段长建，合成器照样出黑场；单轨直读时整截都是画面空档、补黑场。
    let timeline = try await builder.build(try excerpt(doc, from: from, to: to), layout: format.layout, until: to - from)
    let length = slot.length
    let whole = CMTimeRange(start: .zero, end: length)
    let spec = format.spec(gaps: ExportPlanner.uncovered(timeline.videoRanges, until: length))
    let partial = try cache.partial(for: key)
    let writer: AVAssetWriter
    do { writer = try AVAssetWriter(outputURL: partial, fileType: .mov) } catch {
        throw MediaError.failed("建不了缓存段：\(error.localizedDescription)")
    }
    // 编辑表的时长也按 1/90000 记：默认的 1/600 会把段尾不到 1/600 秒的一小截帧（时间线末尾不在格点上时）截出编辑范围，
    // 读的时候就少了这一帧。
    writer.movieTimeScale = 90_000
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: try Exporter.videoHint(spec))
    input.transform = spec.transform
    input.mediaTimeScale = 90_000
    let receiver = Interruptible(inner: writer.inputReceiver(for: input), interrupt: interrupt)
    do {
        try writer.start()
        writer.startSession(atSourceTime: .zero)
        _ = try await feedTranscode(timeline, spec: spec, range: whole, into: receiver,
                                    progress: ProgressGate(total: length) { _ in })
        writer.endSession(atSourceTime: length)
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw MediaError.failed("写缓存段失败：\(writer.error?.localizedDescription ?? "状态 \(writer.status.rawValue)")")
        }
        try cache.commit(partial, key: key)
    } catch {
        if writer.status == .writing { writer.cancelWriting() }
        try? FileManager.default.removeItem(at: partial)
        throw error
    }
}

/// 每交一帧前问一次要不要停。
final class Interruptible: SampleSink {
    let inner: SampleReceiver
    let interrupt: @Sendable () -> Bool

    init(inner: SampleReceiver, interrupt: @escaping @Sendable () -> Bool) {
        self.inner = inner
        self.interrupt = interrupt
    }

    nonisolated(nonsending) func append(_ sampleBuffer: ReadySample) async throws {
        if interrupt() { throw CancellationError() }
        try await inner.append(sampleBuffer)
    }

    func finish() { inner.finish() }
}

/// 缓存里核对过的一段。只在 `with` 里活着：拷到它时才打开，拷完就放。
struct CachedPiece: @unchecked Sendable {
    let asset: AVURLAsset
    let track: AVAssetTrack
    let table: SampleTable
    let length: CMTime

    /// 打开缓存里键 `key` 的段、核对，交给 `body` 用，用完就放。不在了返回 nil；坏了删掉再返回 nil。
    static func with<T>(_ key: String, length: CMTime, in cache: RenderCache,
                        _ body: (CachedPiece) async throws -> T) async throws -> T? {
        guard let url = cache.lookup(key) else { return nil }
        cache.pieceOpened()
        defer { cache.pieceClosed() }
        guard let piece = await open(url, length: length) else {
            cache.discard(key)   // 坏了：删掉，这次当场渲，后台以后重渲
            return nil
        }
        return try await body(piece)
    }

    /// 读得出、没有 B 帧、第一帧是关键帧且从 0 开始、帧首尾相接、盖满整段，才算数。容差两个 1/90000 秒（文件时间刻度）。
    private static func open(_ url: URL, length: CMTime) async -> CachedPiece? {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let table = try? await SampleTable.load(track),
              let first = table.frames.first, let last = table.frames.last, !table.reordered, first.sync else { return nil }
        let tolerance = 2.0 / 90_000
        func near(_ x: CMTime, _ y: CMTime) -> Bool { abs((x - y).seconds) <= tolerance }
        guard near(first.pts, .zero), near(last.end, length),
              zip(table.frames, table.frames.dropFirst()).allSatisfy({ near($0.end, $1.pts) }) else { return nil }
        return CachedPiece(asset: asset, track: track, table: table, length: length)
    }

    /// 原样拷进成片，放在时间线 `offset` 处：第一帧从段头算，每帧到下一帧为止，最后一帧到段尾。返回帧数。
    func copy(at offset: CMTime, into receiver: SampleReceiver, progress: ProgressGate) async throws -> Int {
        let reader = try AVAssetReader(asset: asset)
        let provider = reader.outputProvider(for: AVAssetReaderTrackOutput(track: track, outputSettings: nil))
        try reader.start()
        defer { reader.cancelReading() }
        let frames = table.frames
        var i = 0
        while i < frames.count {
            try Task.checkCancellation()
            guard let s = try await provider.next() else { throw MediaError.failed("缓存段读到头了，还差 \(frames.count - i) 帧") }
            if s.withUnsafeSampleBuffer({ CMSampleBufferGetNumSamples($0) }) == 0 { continue }
            guard abs((s.presentationTimeStamp + table.shift - frames[i].pts).seconds) <= 2.0 / 90_000 else {
                throw MediaError.failed("缓存段帧时间对不上：\((s.presentationTimeStamp + table.shift).seconds) 对 \(frames[i].pts.seconds)")
            }
            let from = i == 0 ? CMTime.zero : frames[i].pts
            let to = i == frames.count - 1 ? length : frames[i + 1].pts
            try await receiver.append(try retimed(s, pts: offset + from, duration: to - from))
            progress.reached(offset + to)
            i += 1
        }
        return frames.count
    }
}

/// 导出的画面按段走缓存：返回（总帧数，当场渲的帧数）。
func feedSegments(_ timeline: ComposedTimeline, doc: Document, spec: TranscodeSpec, cache: RenderCache, locator: AssetLocator,
                  into receiver: SampleReceiver, progress: ProgressGate) async throws -> (frames: Int, rendered: Int) {
    enum Piece {
        case cached(key: String, CMTimeRange)
        case render(CMTimeRange)
    }
    let format = SegmentFormat(spec: spec, layout: timeline.layout)
    let clock = try await FrameClock.make(doc, layout: timeline.layout,
                                          hasVideo: { try await locator.source($0, in: doc).video != nil },
                                          frameStarts: { try await locator.frameStarts($0, in: doc) })
    var pieces: [Piece] = []
    var memo = RecipeMemo()
    for slot in format.slots(SegmentPlan(doc, length: cache.segmentLength).segments, clock: clock, in: doc, memo: &memo) {
        if slot.isEmpty { continue }
        if slot.cacheable, cache.contains(slot.key) {   // 只看在不在，拷到它时才打开
            pieces.append(.cached(key: slot.key, CMTimeRange(start: slot.start, end: slot.end)))
            continue
        }
        if case .render(let r)? = pieces.last {
            pieces[pieces.count - 1] = .render(CMTimeRange(start: r.start, end: slot.end))
        } else {
            pieces.append(.render(CMTimeRange(start: slot.start, end: slot.end)))
        }
    }
    if pieces.count == 1, case .render = pieces[0] {
        let n = try await feedTranscode(timeline, spec: spec, into: receiver, progress: progress)
        return (n, n)
    }
    var frames = 0, rendered = 0
    for p in pieces {
        let range: CMTimeRange
        switch p {
        case .render(let r): range = r
        case .cached(let key, let r):
            if let n = try await CachedPiece.with(key, length: r.duration, in: cache, {
                try await $0.copy(at: r.start, into: receiver, progress: progress)
            }) {
                frames += n
                continue
            }
            range = r   // 拷的时候才发现不在了、坏了：当场渲这一段
        }
        let n = try await feedTranscode(timeline, spec: spec, range: range, into: receiver, progress: progress, finish: false)
        frames += n
        rendered += n
    }
    receiver.finish()
    return (frames, rendered)
}
