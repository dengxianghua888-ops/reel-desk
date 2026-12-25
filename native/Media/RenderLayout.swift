// 画面怎么出：整条时间线走「单轨直读」还是「合成器」，画面多大、帧多长、什么色彩和位深。组装（CompositionBuilder）、
// 导出规格（TranscodeSpec）、后台渲染缓存（SegmentFormat.derive）都用 `RenderLayout.plan` 这一处判断。
//
// - 单轨直读：要出画的片段（带画面、不透明度不是恒为 0）都在一条轨上，都没动过画面（位置、缩放、旋转、不透明度是默认值，
//   没有这几项的关键帧，没有蒙版、模糊、转场，没套 LUT 或强度是 0），转正后和画布一样大、旋转一致，时间线上也没有标题和静图。播放器和读出口直接出原片的帧
//   （10 位、HDR 原样），导出还能纯剪切。
// - 别的都走合成器（Compositor.swift）：画布大小，画布帧率的恒定帧率。
// - 不透明度恒为 0（静态值 0、没有不透明度关键帧）的片段不出画：不进合成的视频轨、不解它的画面，声音照常（K-14a 用它藏
//   旧版的元素、放从视频里拆出来的声音）。
// - 色彩跟领头片段（轨道先后、时间先后第一条要出画的片段）走：合成器按它的标记出画，别的素材由系统先转进这个色彩再交给
//   合成器（SDR 片段放进 HLG 时间线也是这样）。没标的照系统给没标片子的猜法（画高不到 720 按 SMPTE-C、601，否则 709），
//   和直读时播放器、取帧的理解一样。导出时单轨直读照领头片段的标记写（没标的不写），走合成器的按合成器出画的标记写。
import AVFoundation
import CoreMedia
import Foundation
import Kernel

struct RenderLayout: Sendable, Equatable {
    /// 走合成器。
    let composed: Bool
    /// 合成的画面大小（文档的 renderCanvas）；没有画面时为 0。
    let renderSize: CGSize
    /// 合成出帧的间隔：合成画面落在时间线 k × frameDuration 上。
    let frameDuration: CMTime
    /// 有没有画面要出：有要出画的片段，或者合成路线上有标题、静图（要有画布）。没有就只出声音。
    let hasVideo: Bool
    /// 领头片段的色彩标记，原样（单轨直读时导出写进成片；没标为空）。
    let color: ColorTags
    /// 合成器出画的色彩：领头片段的标记，没标或合成器不认的按系统的猜法补上。
    let canvasColor: ColorTags
    let tenBit: Bool
    /// 重编码前的帧大小和朝向：合成路线是画布、不转；单轨直读是领头片段存的尺寸和它的旋转。
    let frame: CGSize
    let transform: CGAffineTransform

    /// `leadHeight`：领头片段存的画高，给没标色彩时猜用（没有按画布高）。
    init(composed: Bool, canvas: Canvas?, hasVideo: Bool = true, color: ColorTags = ColorTags(nil), leadHeight: CGFloat? = nil,
         tenBit: Bool = false, frame: CGSize? = nil, transform: CGAffineTransform = .identity) {
        self.composed = composed
        renderSize = canvas.map { CGSize(width: $0.width, height: $0.height) } ?? .zero
        frameDuration = canvas.map { MediaTime.cmTime($0.frameDuration) } ?? CMTime(value: 1, timescale: 30)
        self.hasVideo = hasVideo
        self.color = color
        canvasColor = color.forCompositing(height: Int(leadHeight ?? renderSize.height))
        self.tenBit = tenBit
        self.frame = frame ?? renderSize
        self.transform = transform
    }

    /// 按文档和各素材的信息定（不建合成）。素材按 id 只打开、读一次格式。
    static func plan(_ doc: Document, source: (String) async throws -> SourceMedia) async throws -> RenderLayout {
        let canvas = doc.renderCanvas
        let size = canvas.map { CGSize(width: $0.width, height: $0.height) } ?? .zero
        var formats: [String: CMFormatDescription?] = [:]
        var lead: (source: SourceMedia, format: CMFormatDescription?)?
        var tenBit = false, drawn = false, plain = true   // drawn：有标题或静图，要合成器画
        var videoTracks = 0
        for track in doc.tracks {
            var onTrack = false
            for clip in track.clips where !clip.alwaysTransparent {
                guard clip.isMedia, !doc.isStillAsset(clip.asset) else { drawn = true; continue }
                let src = try await source(clip.asset)
                guard let video = src.video else { continue }
                if formats[clip.asset] == nil { formats[clip.asset] = try await video.load(.formatDescriptions).first }
                let fd = formats[clip.asset] ?? nil
                tenBit = tenBit || (fd.map(Self.depth) ?? 8) > 8
                onTrack = true
                if let lead, lead.source.transform != src.transform { plain = false }
                if lead == nil { lead = (src, fd) }
                if !clip.untouched || src.displaySize.width.rounded() != size.width || src.displaySize.height.rounded() != size.height {
                    plain = false
                }
            }
            if onTrack { videoTracks += 1 }
        }
        let composed = videoTracks > 1 || drawn || !plain
        guard let lead else {
            // 没有要出画的视频：有标题或静图、有画布时合成器在黑底上画它们；不然只出声音。
            return RenderLayout(composed: drawn, canvas: canvas, hasVideo: drawn && canvas != nil)
        }
        let color = ColorTags(lead.format)
        let stored = try await lead.source.video?.load(.naturalSize) ?? size
        if composed { return RenderLayout(composed: true, canvas: canvas, color: color, leadHeight: stored.height, tenBit: tenBit) }
        return RenderLayout(composed: false, canvas: canvas, color: color, leadHeight: stored.height, tenBit: tenBit,
                            frame: stored, transform: lead.source.transform)
    }

    static func depth(_ fd: CMFormatDescription) -> Int {
        let ext = CMFormatDescriptionGetExtensions(fd) as? [String: Any] ?? [:]
        return MediaProbe.bitDepth(codec: MediaProbe.fourCC(CMFormatDescriptionGetMediaSubType(fd)), extensions: ext)
    }
}

extension Clip {
    /// 不透明度恒为 0：静态值 0，也没有不透明度关键帧。不出画，声音照常。
    var alwaysTransparent: Bool { transform.opacity == 0 && keys[.opacity].isEmpty }

    /// 画面没动过：位置、缩放、旋转、不透明度都是默认值，也没有这几项的关键帧，没有蒙版、模糊、转场，没套 LUT 或强度
    /// 是 0（音量不算）。
    var untouched: Bool {
        transform == Transform() && [ClipProperty.x, .y, .scale, .rotation, .opacity].allSatisfy { keys[$0].isEmpty }
            && mask == nil && blur == nil && transition == nil && (grade?.amount ?? 0) == 0
    }
}

extension ColorTags {
    init(primaries: String?, transfer: String?, matrix: String?) {
        self.init(nil)
        (self.primaries, self.transfer, self.matrix) = (primaries, transfer, matrix)
    }

    /// 合成器出画用的标记：合成器认的（AVVideoComposition 的几种）原样用，别的按系统给没标片子的猜法补：
    /// 画高不到 720 按 SMPTE-C、601，否则 709；传递函数都按 709。
    func forCompositing(height: Int) -> ColorTags {
        let sd = height < 720
        let p: Set<String> = [AVVideoColorPrimaries_ITU_R_709_2, AVVideoColorPrimaries_SMPTE_C, AVVideoColorPrimaries_P3_D65,
                              AVVideoColorPrimaries_ITU_R_2020]
        let t: Set<String> = [AVVideoTransferFunction_ITU_R_709_2, AVVideoTransferFunction_ITU_R_2100_HLG,
                              AVVideoTransferFunction_SMPTE_ST_2084_PQ]
        let m: Set<String> = [AVVideoYCbCrMatrix_ITU_R_709_2, AVVideoYCbCrMatrix_ITU_R_601_4, AVVideoYCbCrMatrix_ITU_R_2020]
        return ColorTags(primaries: primaries.flatMap { p.contains($0) ? $0 : nil }
                             ?? (sd ? AVVideoColorPrimaries_SMPTE_C : AVVideoColorPrimaries_ITU_R_709_2),
                         transfer: transfer.flatMap { t.contains($0) ? $0 : nil } ?? AVVideoTransferFunction_ITU_R_709_2,
                         matrix: matrix.flatMap { m.contains($0) ? $0 : nil }
                             ?? (sd ? AVVideoYCbCrMatrix_ITU_R_601_4 : AVVideoYCbCrMatrix_ITU_R_709_2))
    }
}
