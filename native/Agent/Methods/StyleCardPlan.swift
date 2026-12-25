import Foundation
import Kernel

/// 只构造草稿命令。调用方在同一次读取中取得文档和 basis，用 performInDraft 批量写入并交人工审阅。
public struct StyleCardPlan: Sendable {
    public let commands: [(name: String, params: Data)]
    /// 画布变化影响整个工程，审阅时单列给用户看。
    public let canvasChange: CanvasChange?
    public let volumePreservedReason: String?
    public let reviewTitle: String

    public static func make(card: StyleCardV1, clipID: String, title: String, document: Document,
                            trialID: UUID) throws -> Self {
        try card.validated()
        guard let selected = document.clip(clipID)?.clip else { throw MethodError("clip", "找不到选中的片段") }
        guard selected.duration > 0 else { throw MethodError("clip", "选中的片段为空") }
        guard selected.title == nil, let media = document.assets[selected.asset]?.media,
              !media.still, media.lut == nil, media.width > 0, media.height > 0 else {
            throw MethodError("clip", "请选择一段已登记素材的视频")
        }
        guard media.hasAudio else { throw MethodError("clip", "选中的视频没有音轨") }
        guard StyleCardV1.validText(title, limit: 200) else {
            throw MethodError("title", "标题不能为空，最多 200 个字")
        }
        // 老工程的 renderCanvas 可能按全部已用素材推算。这里要求帧率已确定。
        guard let canvas = document.canvas, canvas.frameDuration.ticks > 0 else {
            throw MethodError("canvas", "工程还没有确定帧率，请先设置画布")
        }
        let frame = canvas.frameDuration.ticks
        let remainder = selected.start % frame
        let (start, startOverflow) = selected.start.addingReportingOverflow(remainder == 0 ? 0 : frame - remainder)
        let (clipEnd, endOverflow) = selected.start.addingReportingOverflow(selected.duration)
        guard !startOverflow, !endOverflow, start < clipEnd else {
            throw MethodError("clip", "片段内没有可放标题的完整帧")
        }
        let preset = card.preset
        let duration = min(preset.titleDurationTicks, clipEnd - start) / frame * frame
        guard duration > 0 else { throw MethodError("clip", "片段内没有可放标题的完整帧") }

        let suffix = trialID.uuidString.lowercased()
        let trackID = "style-title-track-" + suffix
        let titleID = "style-title-" + suffix
        guard document.track(trackID) == nil, document.clip(titleID) == nil else {
            throw MethodError("trialID", "这次试做的文字轨或片段已存在")
        }

        var commands: [(name: String, params: Data)] = []
        func append<C: EditCommand>(_ command: C) throws {
            commands.append((C.name, try CanonicalJSON.encode(command)))
        }

        let canvasChange: CanvasChange?
        if canvas.width != preset.canvasWidth || canvas.height != preset.canvasHeight {
            let new = Canvas(width: preset.canvasWidth, height: preset.canvasHeight,
                             frameDuration: canvas.frameDuration.reduced)
            canvasChange = CanvasChange(old: canvas, new: new)
            try append(SetCanvas(width: new.width, height: new.height, frameDuration: new.frameDuration))
        } else {
            canvasChange = nil
        }
        try append(AddText(track: trackID, id: titleID, start: start, end: start + duration,
                           title: Title(text: title.trimmingCharacters(in: .whitespacesAndNewlines), size: preset.titleSize),
                           x: preset.titlePlacement.x, y: preset.titlePlacement.y))

        let preserved: String?
        if !selected.keys[.volume].isEmpty {
            preserved = "片段已有音量关键帧，保留原音量"
        } else {
            preserved = nil
            if selected.volume != preset.volumePermille {
                try append(SetVolume(clip: clipID, volume: preset.volumePermille))
            }
        }
        return Self(commands: commands, canvasChange: canvasChange, volumePreservedReason: preserved,
                    reviewTitle: "\(card.name)〔\(card.id)@\(card.revision)〕")
    }
}
