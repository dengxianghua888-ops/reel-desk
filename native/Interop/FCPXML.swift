// 写出只读一份已分离的文档（App 调 Engine.exportDocument）。损失清单用快照中的轨道和片段序号定位，
// 原 id、素材标签、路径及书签都不出现在结果中。
import Foundation
import Kernel

enum FCPXML {
    struct Result: Sendable {
        let losses: [Loss]
    }

    struct Loss: Encodable, Equatable, Sendable {
        enum Feature: String, Encodable, Sendable {
            case placeholderMedia, projectName, canvas, title, additionalTrack, stillImage, unsupportedMedia
            case transform, volume, keyframes, mask, blur, lut, transition
            case timing, sourceTimecode, sourceFrameRate, sourceFrameAlignment, variableFrameRate, colorSpace, sourceRotation
        }

        enum Action: String, Encodable, Sendable { case omitted, approximated, relink }

        let feature: Feature
        let action: Action
        let reason: String
        /// 轨道及片段在快照中的位置，从 1 起数。
        let track: Int?
        let clip: Int?
        /// 关键帧的属性名，或导出的匿名资产 id。
        let property: ClipProperty?
        let mediaRef: String?
    }

    /// title 是调用方准备分享的工程显示名；默认不带工程名。真实素材从不打开，文件发布不覆盖。
    @concurrent static func write(_ snapshot: Document, title: String = "剪辑时间线",
                                  to destination: URL) async throws -> Result {
        try Task.checkCancellation()
        guard destination.isFileURL, destination.pathExtension.lowercased() == "fcpxml" else {
            throw KernelError.invalid("互通导出需要本地 .fcpxml 文件")
        }
        let target = destination.standardizedFileURL
        let path = target.path
        let reserved = Set([path, path + ".partial"].map(canonical))
        guard !snapshot.assets.values.contains(where: { reserved.contains(canonical($0.path)) }) else {
            throw KernelError.invalid("输出位置是已登记的素材位置")
        }
        var writer = FCPXMLWriter(snapshot)
        let data = try writer.render(title: title)
        try AtomicFileExport.write(to: path) { partial in
            try data.write(to: URL(fileURLWithPath: partial))
            try Task.checkCancellation()
        }
        return Result(losses: writer.losses)
    }

    private static func canonical(_ path: String) -> String {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        return url.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(url.lastPathComponent).path
    }
}

private struct FCPXMLWriter {
    typealias Units = Int128
    typealias Feature = FCPXML.Loss.Feature
    typealias Action = FCPXML.Loss.Action

    struct Format: Hashable {
        let width: Int
        let height: Int
        let frame: FrameDuration
    }

    struct Placement {
        let node: XMLElement
        let offset: Units
        let start: Units
        let duration: Units
        var end: Units { offset + duration }
    }

    let snapshot: Document
    let canvas: Canvas
    let grid: FCPXMLTime
    let resources = XMLElement(name: "resources")
    var formats: [Format: String] = [:]
    var aliases: [String: String] = [:]
    var losses: [FCPXML.Loss] = []

    init(_ snapshot: Document) {
        self.snapshot = snapshot
        canvas = snapshot.renderCanvas ?? Canvas(width: 1920, height: 1080,
                                                 frameDuration: FrameDuration(value: 1, timescale: 30))
        grid = FCPXMLTime(frame: canvas.frameDuration.reduced)
    }

    mutating func render(title proposedTitle: String) throws -> Data {
        let title = shareableTitle(proposedTitle)
        if snapshot.renderCanvas == nil { loss(.canvas, .approximated, "无画布，使用 1920×1080、30 帧") }
        let format = formatID(Format(width: canvas.width, height: canvas.height, frame: canvas.frameDuration.reduced))
        let main = snapshot.tracks.firstIndex { track in
            track.clips.contains { clip in
                guard let media = snapshot.assets[clip.asset]?.media else { return false }
                return Self.hasVideo(media) && !media.still
            }
        }
        let sound = snapshot.tracks.indices.first { index in
            index != main && snapshot.tracks[index].clips.contains { clip in
                snapshot.assets[clip.asset].map { Self.audioOnly($0.media) } ?? false
            }
        }

        let spine = XMLElement(name: "spine")
        var primary: [Placement] = [], audio: [Placement] = []
        var cursor: Units = 0, timelineEnd: Units = 0
        for (t, track) in snapshot.tracks.enumerated() {
            try Task.checkCancellation()
            timelineEnd = max(timelineEnd, grid.ticks(track.end))
            for (c, clip) in track.clips.enumerated() {
                if c % 256 == 0 { try Task.checkCancellation() }
                let at = (t + 1, c + 1)
                recordEffects(clip, at: at)
                if clip.title != nil {
                    loss(.title, .omitted, "不转换标题文字、字号与排版", at: at)
                    continue
                }
                guard let asset = snapshot.assets[clip.asset] else {
                    throw KernelError.invalid("快照中有片段缺少素材登记")
                }
                let media = asset.media
                if media.still {
                    loss(.stillImage, .omitted, "不转换静态图片", at: at)
                } else if !Self.hasVideo(media) && !media.hasAudio {
                    loss(.unsupportedMedia, .omitted, "素材没有可映射的画面或声音", at: at)
                } else if t == main {
                    guard let item = try place(clip, asset: asset, at: at, primary: true) else { continue }
                    if cursor < item.offset { primary.append(try gap(cursor, item.offset)) }
                    primary.append(item)
                    cursor = item.end
                } else if t == sound && Self.audioOnly(media) {
                    if let item = try place(clip, asset: asset, at: at, primary: false) { audio.append(item) }
                } else {
                    loss(.additionalTrack, .omitted, "只转换主视频轨和一路独立音轨", at: at)
                }
            }
        }
        // 音频可以跨切点，且可以在主视频结束后继续。间隙也能作为连接片段的锚点。
        let end = max(cursor, grid.nearest(timelineEnd), grid.roundUp(audio.last?.end ?? 0))
        if cursor < end { primary.append(try gap(cursor, end)) }
        var anchor = 0
        for sound in audio {
            while primary[anchor].end <= sound.offset { anchor += 1 }
            let parent = primary[anchor]
            let offset = parent.start + sound.offset - parent.offset
            attribute("offset", try grid.xml(offset), on: sound.node)
            parent.node.addChild(sound.node)
        }
        for item in primary { spine.addChild(item.node) }

        let root = element("fcpxml", [("version", "1.10")])
        root.addChild(resources)
        let project = element("project", [("name", title)])
        root.addChild(project)
        let sequence = element("sequence", [("format", format), ("duration", try grid.xml(end)), ("tcStart", "0s")])
        project.addChild(sequence)
        sequence.addChild(spine)
        return Data(("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!DOCTYPE fcpxml>\n"
                     + root.xmlString(options: [.nodePrettyPrint]) + "\n").utf8)
    }

    private mutating func shareableTitle(_ proposed: String) -> String {
        var accounts = Set([NSUserName(), NSFullUserName()].filter { !$0.isEmpty })
        for asset in snapshot.assets.values {
            let path = (asset.path as NSString).pathComponents
            if path.count > 2, ["Users", "home"].contains(path[1]) { accounts.insert(path[2]) }
        }
        let validXML = proposed.unicodeScalars.allSatisfy {
            switch $0.value {
            case 0x20...0xD7FF, 0xE000...0xFFFD, 0x10000...0x10FFFF: true
            default: false
            }
        }
        guard !proposed.isEmpty, validXML, !proposed.contains("/"), !proposed.contains("\\"),
              !accounts.contains(where: { proposed.localizedCaseInsensitiveContains($0) }) else {
            loss(.projectName, .omitted, "使用通用名称，避免写出本机身份或无效字符")
            return "剪辑时间线"
        }
        return proposed
    }

    private mutating func place(_ clip: Clip, asset: Asset, at: (Int, Int), primary: Bool) throws -> Placement? {
        let media = asset.media
        let originalOffset = grid.ticks(clip.start)
        let originalDuration = grid.ticks(clip.duration)
        let start = grid.ticks(clip.sourceIn)
        let offset = primary ? grid.nearest(originalOffset) : originalOffset
        // 视频位置与长度对齐项目帧格；保留源入点。向上取整也不可越过源素材末尾。
        let duration = primary
            ? min(grid.nearest(originalOffset + originalDuration) - offset,
                  grid.roundDown(grid.ticks(media.duration - clip.sourceIn)))
            : originalDuration
        guard duration > 0 else {
            loss(.timing, .omitted, "对齐帧格后没有完整一帧", at: at)
            return nil
        }
        if offset != originalOffset || duration != originalDuration {
            loss(.timing, .approximated, "时间线位置或源出点已对齐项目帧格", at: at)
        }
        if Self.hasVideo(media), media.frameDuration > 0 {
            let sourceFrame = grid.ticks(media.frameDuration)
            if start % sourceFrame != 0 || (start + duration) % sourceFrame != 0 {
                loss(.sourceFrameAlignment, .approximated, "源裁点不在标称素材帧格，导入软件可能重新对齐", at: at)
            }
        }
        let ref = try mediaID(asset)
        loss(.placeholderMedia, .relink, "使用匿名占位，需手工关联原片", at: at, ref: ref)
        let enabled = Self.hasVideo(media) ? (media.hasAudio ? "all" : "video") : "audio"
        var attrs = [("ref", ref), ("name", ref), ("start", try grid.xml(start)),
                     ("duration", try grid.xml(duration)), ("srcEnable", enabled)]
        if primary { attrs.append(("offset", try grid.xml(offset))) }
        else { attrs += [("lane", "-1"), ("audioRole", "music")] }
        return Placement(node: element("asset-clip", attrs), offset: offset, start: start, duration: duration)
    }

    private mutating func formatID(_ format: Format) -> String {
        if let id = formats[format] { return id }
        let id = "f\(formats.count + 1)"
        formats[format] = id
        resources.addChild(element("format", [("id", id), ("width", "\(format.width)"), ("height", "\(format.height)"),
                                             ("frameDuration", "\(format.frame.value)/\(format.frame.timescale)s")]))
        return id
    }

    private mutating func mediaID(_ asset: Asset) throws -> String {
        if let id = aliases[asset.id] { return id }
        let id = "A\(aliases.count + 1)"
        aliases[asset.id] = id
        let media = asset.media
        let video = Self.hasVideo(media)
        var attrs = [("id", id), ("name", id), ("start", "0s"), ("duration", try grid.xml(grid.ticks(media.duration)))]
        if video {
            let frame = media.frameDuration > 0 ? FrameDuration(ticks: media.frameDuration) : canvas.frameDuration.reduced
            attrs += [("hasVideo", "1"), ("videoSources", "1"),
                      ("format", formatID(Format(width: media.width, height: media.height, frame: frame)))]
            if media.frameDuration == 0 { loss(.sourceFrameRate, .approximated, "素材帧率未知，暂用工程帧率", ref: id) }
            if media.variableFrameRate { loss(.variableFrameRate, .approximated, "只记录标称帧长，不转换逐帧时序", ref: id) }
            if media.rotation != 0 { loss(.sourceRotation, .omitted, "未携带素材旋转标记", ref: id) }
            if [media.primaries, media.transfer, media.matrix].contains(where: { !$0.isEmpty && $0 != "BT.709" }) {
                loss(.colorSpace, .omitted, "未携带非 BT.709 色彩标记", ref: id)
            }
        }
        // 内核只存相对素材时间，没有容器的源时码原点。
        loss(.sourceTimecode, .approximated, "快照无源时码原点，按零时码写出", ref: id)
        if media.hasAudio { attrs += [("hasAudio", "1"), ("audioSources", "1")] }
        let node = element("asset", attrs)
        let url = "file:///__editing_agent_media__/\(id).\(video ? "mov" : "wav")"
        node.addChild(element("media-rep", [("kind", "original-media"), ("src", url)]))
        resources.addChild(node)
        return id
    }

    private mutating func recordEffects(_ clip: Clip, at: (Int, Int)) {
        if clip.transform != Transform() { loss(.transform, .omitted, "未转换画面变换", at: at) }
        if clip.volume != 1000 { loss(.volume, .omitted, "未转换音量调整", at: at) }
        for property in clip.keys.properties {
            loss(.keyframes, .omitted, "未转换关键帧动画", at: at, property: property)
        }
        if clip.mask != nil { loss(.mask, .omitted, "未转换蒙版", at: at) }
        if clip.blur != nil { loss(.blur, .omitted, "未转换模糊", at: at) }
        if clip.grade != nil { loss(.lut, .omitted, "未转换 LUT", at: at) }
        if clip.transition != nil { loss(.transition, .omitted, "未转换转场", at: at) }
    }

    private mutating func loss(_ feature: Feature, _ action: Action, _ reason: String,
                               at: (Int, Int)? = nil, property: ClipProperty? = nil, ref: String? = nil) {
        losses.append(.init(feature: feature, action: action, reason: reason,
                            track: at?.0, clip: at?.1, property: property, mediaRef: ref))
    }

    private func gap(_ start: Units, _ end: Units) throws -> Placement {
        let node = element("gap", [("start", "0s"), ("offset", try grid.xml(start)), ("duration", try grid.xml(end - start))])
        return Placement(node: node, offset: start, start: 0, duration: end - start)
    }

    private func element(_ name: String, _ attrs: [(String, String)]) -> XMLElement {
        let node = XMLElement(name: name)
        for (name, value) in attrs { attribute(name, value, on: node) }
        return node
    }

    private func attribute(_ name: String, _ value: String, on element: XMLElement) {
        let attr = XMLNode(kind: .attribute)
        attr.name = name
        attr.stringValue = value
        element.addAttribute(attr)
    }

    private static func hasVideo(_ media: MediaInfo) -> Bool { media.width > 0 && media.height > 0 }
    private static func audioOnly(_ media: MediaInfo) -> Bool { media.hasAudio && !hasVideo(media) && !media.still }
}
