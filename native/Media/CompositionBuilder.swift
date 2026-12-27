// 组装：内核的 Document（轨道、片段，时间单位 flick）→ 系统的合成描述（AVComposition）加音频混合，走合成器时再加
// 一份视频合成（AVVideoComposition，画面由 Compositor.swift 出）。
//
// 剪切只改描述，不搬媒体数据；预览、导出、取画面都读这一份（方案第 4 节第 5 条）。
// - 内核的每条轨道对应一条合成视频轨和一条合成音频轨（素材有才建）。片段按素材 id 引用，文件先查文档里登记的素材
//   （见 AssetLocator），没登记的由调用方的解析函数给。
// - 走单轨直读还是合成器、画面多大、什么色彩，见 RenderLayout.swift。单轨直读不建视频合成，播放器直接出原片的帧。
// - 走合成器时：轨道先后就是叠放先后，后面的轨道盖在前面的上面；文字片段（标题）和静图不进合成轨道，作为一层进合成
//   指令；另加一条底轨撑满整条时间线（CanvasFiller），时间线末尾只有它们也能播到、读到。
// - 不透明度恒为 0 的片段不进视频轨（不解它的画面），声音照常。
// - 转场：窗口只看内核的 `Document.transitionWindow`（第 8 条），这里不另算。前片在出点后多放到窗口结束、本片在入点前
//   提前从窗口开始放；素材不够（窗口里标了停帧）就把首帧、尾帧拉长。两段要叠，所以一条内核轨道按需要用两条合成视频轨
//   （A/B），和前面的片段叠不上的才放到另一条：以切点为中心的窗口互不重叠，叠的只有相邻两片，两条够用。没有转场时
//   还是一条，单轨直读不受影响。窗口里那一截的层带着从哪一层过渡进来，怎么画见 Compositor.swift、Blends.swift。
// - LUT：片段套了、强度不是 0 时组装读进来（找回文件的办法和原片一样），挂在层上。
// - 音频按包时间戳摆放：源片音频时间戳上的空洞处把片段切开，空洞在合成里是空的（静音），不让解码器吃掉空洞后整体提前
//   （切法见 SourceMedia.audioPieces）。音频混合只用来给调过音量的轨挂处理插头（Volume.swift），不用它调音量；
//   都没调过时没有音频混合。导出的声音不读这份（ExportAudio.swift 按片段从源片读、自己混）。
import AVFoundation
import CoreMedia
import Foundation
import Kernel

/// 组装结果。里面的对象建好以后不再改，可以交给别的线程读。
public struct ComposedTimeline: @unchecked Sendable {
    public let composition: AVComposition
    public let audioMix: AVAudioMix?
    /// 走合成器时的视频合成（预览、导出、取画面都挂它）；单轨直读时为 nil。
    public let videoComposition: AVVideoComposition?
    /// 合成的画面大小（文档的 renderCanvas）；没有画面时为 0。
    public let renderSize: CGSize
    /// 最后一个片段的结束位置，flick。
    public let duration: Ticks
    /// 每个片段落在合成里的位置，按轨道、时间排好。
    public let segments: [Segment]
    /// 播放器、读出口出帧的时间段：单轨直读是各视频片段占的位置，别处是空档、不出帧；走合成器是整条。
    let videoRanges: [CMTimeRange]
    /// 画面怎么出（RenderLayout.swift）。渲染缓存按段渲时要用整条时间线的这一份（见 SegmentRender.swift）。
    let layout: RenderLayout

    public struct Segment: Equatable, Sendable {
        public let track: String
        public let clip: String
        public let asset: String
        public let start: Ticks
        public let end: Ticks
        public let sourceIn: Ticks
    }
}

public final class CompositionBuilder: Sendable {
    let locator: AssetLocator

    /// `catalog` 可以和导出共用，打开过的素材不再读文件头。
    public init(catalog: SourceCatalog = SourceCatalog()) {
        locator = AssetLocator(catalog: catalog)
    }

    public func build(_ doc: Document) async throws -> ComposedTimeline {
        try await build(doc, layout: nil)
    }

    /// `layout` 给了就照它出画面（要不要视频合成、画面大小、帧率），不按这份文档自己算：渲染缓存把时间线切成段单独渲，
    /// 每段要和整条时间线出一样的画面。`until`：时间线至少这么长（截出来的段可能是一截空档，片段比段短）。
    func build(_ doc: Document, layout forced: RenderLayout?, until: Ticks = 0) async throws -> ComposedTimeline {
        let locator = self.locator
        let layout = if let forced { forced } else {
            try await RenderLayout.plan(doc) { try await locator.source($0, in: doc) }
        }
        let comp = AVMutableComposition()
        var segments: [ComposedTimeline.Segment] = []
        var stack: [[Placed]] = []
        var videoRanges: [CMTimeRange] = []
        var audioParams: [AVAudioMixInputParameters] = []

        for track in doc.tracks {
            let clips = track.clips
            var sources: [SourceMedia?] = []
            var stills: [Int: StillArtwork] = [:]
            for (k, clip) in clips.enumerated() {
                let still = doc.isStillAsset(clip.asset)
                if still { stills[k] = try await locator.still(clip, in: doc, canvas: layout.renderSize) }
                guard clip.isMedia, !still else { sources.append(nil); continue }
                let src = try await locator.source(clip.asset, in: doc)
                guard MediaTime.range(clip.sourceIn, clip.sourceOut).end <= src.duration + CMTime(value: 1, timescale: 1000) else {
                    throw MediaError.invalid("片段 \(clip.id) 的出点超过素材 \(clip.asset) 的时长")
                }
                sources.append(src)
            }
            let shows = clips.indices.map { k in
                !clips[k].alwaysTransparent && (sources[k]?.video != nil || stills[k] != nil || clips[k].title != nil)
            }
            let windows = Self.windows(clips, shows: shows, in: doc)
            var picture: [(track: AVMutableCompositionTrack, until: Ticks)] = []   // A/B：每条放到哪儿了
            var layers: [Int: CanvasLayer] = [:]
            for (k, clip) in clips.enumerated() {
                var lut: CubeLUT?
                if shows[k], let grade = clip.grade, grade.amount > 0 { lut = try await locator.lut(grade.lut, in: doc) }
                guard let src = sources[k] else {
                    let content = stills[k].map(CanvasLayer.Content.still) ?? clip.title.map { .title(TitleArtwork($0)) }
                    if shows[k], let content { layers[k] = CanvasLayer(clip: clip, content: content, lut: lut) }
                    continue
                }
                let range = MediaTime.range(clip.sourceIn, clip.sourceOut)
                let at = MediaTime.cmTime(clip.start)
                if shows[k] {
                    let next = k + 1 < clips.count ? windows[k + 1] : nil
                    let lead = windows[k].map { $0.previous == nil ? 0 : clip.start - $0.range.lowerBound } ?? 0
                    let tail = next.map { $0.previous == nil ? 0 : $0.range.upperBound - clip.end } ?? 0
                    let slot = picture.firstIndex { $0.until <= clip.start - lead } ?? picture.count
                    if slot == picture.count {
                        guard let t = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                            throw MediaError.failed("建不了合成视频轨")
                        }
                        t.preferredTransform = src.transform   // 单轨直读时播放器、取帧照它转正
                        picture.append((t, 0))
                    }
                    picture[slot].until = clip.end + tail
                    let vTrack = picture[slot].track
                    try await place(clip, src, into: vTrack, lead: lead, holdHead: windows[k]?.clipHolds ?? false,
                                    tail: tail, holdTail: next?.previousHolds ?? false, in: doc)
                    layers[k] = CanvasLayer(clip: clip, content: .video(track: vTrack.trackID, transform: src.transform), lut: lut)
                    videoRanges.append(CMTimeRange(start: at, duration: range.duration))
                }
                segments.append(.init(track: track.id, clip: clip.id, asset: clip.asset, start: clip.start, end: clip.end,
                                      sourceIn: clip.sourceIn))
            }
            let laid = Self.lay(clips, layers: layers, windows: windows)
            if !laid.isEmpty { stack.append(laid) }
            // 声音照 `Sounding` 摆：有转场的轨分成 A/B 两条合成音轨，各挂各的处理插头（和导出乘同一个倍数）。
            var audio: [String: (src: SourceMedia, track: AVAssetTrack)] = [:]
            for (k, clip) in clips.enumerated() { if let src = sources[k], let a = src.audio { audio[clip.id] = (src, a) } }
            for lane in Sounding.lanes(track, in: doc) {
                var aTrack: AVMutableCompositionTrack?
                var sounding: [Sounding] = []
                for s in lane {
                    guard let (src, a) = audio[s.clip.id] else { continue }
                    if aTrack == nil { aTrack = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) }
                    for p in s.pieces {
                        for piece in src.audioPieces(MediaTime.range(p.from, p.to)) {
                            try insert(piece.source, of: a, into: aTrack, at: MediaTime.cmTime(p.at) + piece.offset)
                        }
                    }
                    sounding.append(s)
                }
                if let aTrack, let p = VolumeTap.parameters(for: aTrack, clips: sounding) { audioParams.append(p) }
            }
        }

        let duration = max(doc.tracks.map(\.end).max() ?? 0, until)
        var videoComposition: AVVideoComposition?
        if layout.composed, layout.hasVideo, layout.renderSize.width > 0, duration > 0 {
            let end = MediaTime.cmTime(duration)
            guard let floor = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw MediaError.failed("建不了合成底轨")
            }
            try await CanvasFiller.lay(floor, until: end, catalog: locator.catalog)
            videoComposition = Self.canvas(stack, duration: end, layout: layout)
            videoRanges = [CMTimeRange(start: .zero, end: end)]
        }
        var mix: AVAudioMix?
        if !audioParams.isEmpty {
            let m = AVMutableAudioMix()
            m.inputParameters = audioParams
            mix = m.copy() as? AVAudioMix
        }
        guard let frozen = comp.copy() as? AVComposition else { throw MediaError.invalid("合成描述复制失败") }
        return ComposedTimeline(composition: frozen, audioMix: mix, videoComposition: videoComposition,
                                renderSize: layout.renderSize, duration: duration, segments: segments,
                                videoRanges: videoRanges, layout: layout)
    }

    /// 一层和它在时间线上占的位置。
    struct Placed {
        let range: CMTimeRange
        let layer: CanvasLayer
    }

    /// 一条轨道上每个片段开头能画出来的转场窗口：内核给的（`Document.transitionWindow`），本片要出画，紧挨着的前片也要
    /// 出画（淡入不看前片）。不出画的那边没有画面可接，按没有转场画。
    static func windows(_ clips: [Clip], shows: [Bool], in doc: Document) -> [TransitionWindow?] {
        clips.indices.map { k in
            guard shows[k], clips[k].transition != nil, let w = doc.transitionWindow(clip: clips[k].id) else { return nil }
            return w.previous == nil || shows[k - 1] ? w : nil
        }
    }

    /// 一条轨道按时间切开，每一截画什么（层的起止、窗口的边都是切点）：片段自己那截是它的层；窗口里是本片的层，带着从
    /// 哪一层过渡进来（前片，前片那截本身可能也在淡入；淡入时没有）。没有层的地方不放。
    static func lay(_ clips: [Clip], layers: [Int: CanvasLayer], windows: [TransitionWindow?]) -> [Placed] {
        var cuts: Set<Ticks> = []
        for (k, c) in clips.enumerated() where layers[k] != nil {
            cuts.formUnion([c.start, c.end])
            if let w = windows[k] { cuts.formUnion([w.range.lowerBound, w.range.upperBound]) }
        }
        func shown(_ k: Int, at a: Ticks) -> CanvasLayer? {
            guard var layer = layers[k] else { return nil }
            guard let w = windows[k], w.range.contains(a), let kind = clips[k].transition?.kind else { return layer }
            layer.blend = Blend(from: w.previous == nil ? nil : shown(k - 1, at: a), kind: kind,
                                window: MediaTime.range(w.range.lowerBound, w.range.upperBound))
            return layer
        }
        let points = cuts.sorted()
        var out: [Placed] = []
        var i = -1   // 起点不晚于这一截的最后一个片段
        for (a, b) in zip(points, points.dropFirst()) {
            while i + 1 < clips.count, clips[i + 1].start <= a { i += 1 }
            let k: Int? = if i + 1 < clips.count, windows[i + 1]?.range.contains(a) == true { i + 1 }
                else if i >= 0, a < clips[i].end { i } else { nil }
            if let k, let layer = shown(k, at: a) { out.append(Placed(range: MediaTime.range(a, b), layer: layer)) }
        }
        return out
    }

    /// 片段的画面放进合成视频轨：窗口要的话前头提前 `lead`、后头多放 `tail`；素材够就接着放，不够（停帧）就把首帧、
    /// 尾帧拉长。
    private func place(_ clip: Clip, _ src: SourceMedia, into track: AVMutableCompositionTrack, lead: Ticks, holdHead: Bool,
                       tail: Ticks, holdTail: Bool, in doc: Document) async throws {
        var from = clip.sourceIn, to = clip.sourceOut, at = clip.start
        if lead > 0, holdHead {
            try await hold(src, frameAt: clip.sourceIn, length: lead, into: track, at: clip.start - lead)
        } else {
            (from, at) = (from - lead, at - lead)
        }
        if !holdTail { to += tail }
        try insertVideo(MediaTime.range(from, to), of: src, into: track, at: MediaTime.cmTime(at))
        if tail > 0, holdTail { try await hold(src, frameAt: clip.sourceOut - 1, length: tail, into: track, at: clip.end) }
    }

    /// 素材时间 `t` 处显示的那一帧拉长成 `length`，放在时间线 `at`。那一帧用样本游标直接定位（起点不晚于 t 的最后一帧，
    /// 到下一帧起点或视频轨末尾前一个 flick 为止，免得碰到下一帧），不读整张帧表：组装在前台，花的时间不跟素材长短走
    /// （不变量第 1 条）。素材时长可能比视频轨长（声音长一点、最后一帧不占时长），这样找出来不剩东西、或者定位不了时，
    /// 取视频轨里离 t 最近的 1 毫秒（盖不到两帧）。
    private func hold(_ src: SourceMedia, frameAt t: Ticks, length: Ticks, into track: AVMutableCompositionTrack,
                      at: Ticks) async throws {
        guard let video = src.video else { return }
        let span = try await video.load(.timeRange)
        let ms = TimeBase.perSecond / 1000
        let lo = MediaTime.ticks(span.start) ?? 0, hi = max(lo + 1, MediaTime.ticks(span.end) ?? t + ms)
        let from = max(lo, min(t, hi - ms))
        var range = MediaTime.range(from, min(hi, from + ms))
        if let frame = try await SourceCatalog.frame(at: MediaTime.cmTime(t), in: video) {
            // 和帧表一样向上取整到 flick：不把前一帧的一丝截进来。
            let up = { MediaTime.ticks(CMTimeConvertScale($0, timescale: MediaTime.timescale, method: .roundTowardPositiveInfinity)) }
            if let start = up(frame.start), let next = up(frame.end), min(next, hi) - 1 > start {
                range = MediaTime.range(start, min(next, hi) - 1)
            }
        }
        let pos = MediaTime.cmTime(at)
        try insert(range, of: video, into: track, at: pos)
        track.scaleTimeRange(CMTimeRange(start: pos, duration: range.duration), toDuration: MediaTime.cmTime(length))
    }

    /// 片段入点早于素材首帧（开头有空编辑）时，首帧提前到片段起点显示：首帧单独放进去、拉长盖住空的那一小段，
    /// 后面的帧照原时间放，和声音对得上（纯剪切的 CutPiece.outTiming 同样处理）。不然片段开头在合成里是空的：
    /// 预览停在那里出不了画、取画面是黑的、重编码多出一帧。
    private func insertVideo(_ range: CMTimeRange, of src: SourceMedia, into target: AVMutableCompositionTrack?,
                             at time: CMTime) throws {
        guard let video = src.video else { return }
        guard let first = src.firstFrame, let target, range.start < first.start, first.start < range.end else {
            return try insert(range, of: video, into: target, at: time)
        }
        let firstEnd = min(first.end, range.end)
        try insert(CMTimeRange(start: first.start, end: firstEnd), of: video, into: target, at: time)
        target.scaleTimeRange(CMTimeRange(start: time, end: time + (firstEnd - first.start)), toDuration: firstEnd - range.start)
        if firstEnd < range.end {
            try insert(CMTimeRange(start: firstEnd, end: range.end), of: video, into: target, at: time + (firstEnd - range.start))
        }
    }

    private func insert(_ range: CMTimeRange, of track: AVAssetTrack, into target: AVMutableCompositionTrack?,
                        at time: CMTime) throws {
        do {
            try target?.insertTimeRange(range, of: track, at: time)
        } catch {
            throw MediaError.invalid("放不进合成：\(error.localizedDescription)")
        }
    }

    /// 走合成器的视频合成：按各层起止切成时间段，每段带每条轨上盖住这一段的那一层（轨道先后，后面的在上面）；
    /// 没有层的时间段是黑场。各轨的层按起点排好、互不重叠，一趟扫过去。
    static func canvas(_ stack: [[Placed]], duration: CMTime, layout: RenderLayout) -> AVVideoComposition {
        var cuts: Set<CMTime> = [.zero, duration]
        for t in stack { for p in t { cuts.insert(p.range.start); cuts.insert(p.range.end) } }
        let points = cuts.filter { $0 <= duration }.sorted()
        let tracks = stack.map { $0.sorted { $0.range.start < $1.range.start } }
        var next = [Int](repeating: 0, count: tracks.count)
        var instructions: [any AVVideoCompositionInstructionProtocol] = []
        for (a, b) in zip(points, points.dropFirst()) where a < b {
            var layers: [CanvasLayer] = []
            for (k, track) in tracks.enumerated() {
                while next[k] < track.count, track[next[k]].range.end <= a { next[k] += 1 }
                if next[k] < track.count, track[next[k]].range.start <= a { layers.append(track[next[k]].layer) }
            }
            instructions.append(CanvasInstruction(timeRange: CMTimeRange(start: a, end: b), layers: layers, color: layout.canvasColor,
                                                  canvas: layout.renderSize))
        }
        let color = layout.canvasColor
        let cfg = AVVideoComposition.Configuration(
            colorPrimaries: color.primaries, colorTransferFunction: color.transfer, colorYCbCrMatrix: color.matrix,
            customVideoCompositorClass: layout.tenBit ? CanvasCompositor10.self : CanvasCompositor.self,
            frameDuration: layout.frameDuration, instructions: instructions, renderSize: layout.renderSize)
        return AVVideoComposition(configuration: cfg)
    }
}
