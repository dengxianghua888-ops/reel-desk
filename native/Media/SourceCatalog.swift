// 素材打开后的缓存：AVURLAsset、第一条视频轨和音频轨、时长、旋转、音频时间戳上的空洞。
// 按 URL 缓存，组装、预览、导出共用；只读文件头和样本表，不读媒体数据。给了 `version`（文件身份）时还要对得上：
// 同一个路径换了文件（relink_asset 换到同路径的新文件）就丢掉旧的重新打开。
// 最多留 `capacity` 条，超了先丢最久没用的；换作品时调 `removeAll()` 清空。
import AVFoundation
import CoreMedia
import Foundation
import Kernel

/// 一条素材打开后的样子。
public struct SourceMedia: @unchecked Sendable {
    public let url: URL
    public let asset: AVURLAsset
    public let duration: CMTime
    public let video: AVAssetTrack?
    public let audio: AVAssetTrack?
    /// 视频轨的 preferredTransform（旋转），平移已归正：转过以后的画面左上角落在 (0, 0)。
    /// 有的文件（如 ffmpeg 写的 display_rotation）只记旋转不记平移，播放器自己会归正，合成器的图层指令不会。
    public let transform: CGAffineTransform
    /// 视频显示尺寸（转过以后）。
    public let displaySize: CGSize
    /// 视频第一帧在轨道时间上显示的区间。文件开头有空编辑时不从 0 开始（手机和 ffmpeg 写的可变帧率片子常见，
    /// 首帧在 1/120 秒）；组装时据此把首帧拉到片段起点（见 CompositionBuilder.insertVideo）。拿不准时为 nil。
    public let firstFrame: CMTimeRange?
    /// 音频轨时间戳上的空洞（轨道时间）。解码器一口气读过去会把空洞吃掉、后面整体提前，
    /// 所以组装和导出都按空洞把音频切开摆放，空洞里是静音（检查点一第五项）。
    public let audioGaps: [CMTimeRange]
}

public actor SourceCatalog {
    private var cache: [URL: SourceMedia] = [:]
    /// 最近用过的在后面。
    private var recent: [URL] = []
    /// 缓存里每条打开时的文件身份（调用方给的；没给为 nil）。
    private var versions: [URL: String] = [:]
    /// 视频帧起点表（frameStarts），和缓存里那条的 AVURLAsset 对应；那条作废、淘汰时一起清。
    private var starts: [URL: (asset: ObjectIdentifier, table: [Ticks]?)] = [:]
    /// 解析好的 LUT（CubeLUT.swift），按文件身份对：换了文件重读。最多留 `lutCapacity` 个，超了全清（很少用到这么多）。
    private var luts: [URL: (version: String?, lut: CubeLUT)] = [:]
    static let lutCapacity = 16
    public nonisolated let capacity: Int
    /// 解好的静图（StillImage.swift）。合成器在自己的队列上取，不走这个 actor。
    nonisolated let stills = StillCache()

    public init(capacity: Int = 256) {
        self.capacity = max(1, capacity)
    }

    /// 缓存里现在有几条。
    public var count: Int { cache.count }

    /// 清空缓存（换作品时用）。已经交出去的 SourceMedia 照样能用。
    public func removeAll() {
        cache.removeAll()
        recent.removeAll()
        versions.removeAll()
        starts.removeAll()
        luts.removeAll()
        stills.removeAll()
    }

    /// 读一个 LUT 文件（或从缓存取）。`version` 同 `source`。解析不在这个 actor 上做，不挡别的素材。
    public func lut(_ url: URL, version: String? = nil) async throws -> CubeLUT {
        if let hit = luts[url], hit.version == version { return hit.lut }
        let lut = try await Task.detached(priority: .userInitiated) { try CubeLUT.load(url) }.value
        if luts.count >= Self.lutCapacity { luts.removeAll() }
        luts[url] = (version, lut)
        return lut
    }

    /// 打开（或从缓存取）一条素材。`version` 是文件身份（AssetLocator 给登记里的大小、修改时间、指纹）：
    /// 和缓存里那条打开时的不一样就重新打开；不给只按 URL。
    public func source(_ url: URL, version: String? = nil) async throws -> SourceMedia {
        if let hit = cache[url], version == nil || versions[url] == version {
            touch(url)
            return hit
        }
        let asset = AVURLAsset(url: url)
        let duration: CMTime
        let tracks: [AVAssetTrack]
        do {
            (duration, tracks) = try await asset.load(.duration, .tracks)
        } catch {
            throw MediaError.unreadable("\(url.lastPathComponent)：\(error.localizedDescription)")
        }
        let video = tracks.first { $0.mediaType == .video }
        let audio = tracks.first { $0.mediaType == .audio }
        guard video != nil || audio != nil else { throw MediaError.noMedia(url.lastPathComponent) }
        var transform = CGAffineTransform.identity
        var display = CGSize.zero
        var first: CMTimeRange?
        if let video {
            let (size, t) = try await video.load(.naturalSize, .preferredTransform)
            let r = CGRect(origin: .zero, size: size).applying(t)
            transform = t.concatenating(CGAffineTransform(translationX: -r.minX, y: -r.minY))
            display = CGSize(width: abs(r.width.rounded()), height: abs(r.height.rounded()))
            first = try await firstFrame(video)
        }
        var gaps: [CMTimeRange] = []
        if let audio { gaps = try await audioGaps(audio) }
        let s = SourceMedia(url: url, asset: asset, duration: duration, video: video, audio: audio, transform: transform,
                            displaySize: display, firstFrame: first, audioGaps: gaps)
        if let version, versions[url] != version { (cache[url], starts[url]) = (nil, nil) }   // 同路径换了文件：旧的作废
        if cache[url] == nil {   // 中途 await 时别的调用可能已经放进来了
            cache[url] = s
            versions[url] = version
            if cache.count > capacity {
                let old = recent.removeFirst()
                (cache[old], versions[old], starts[old]) = (nil, nil, nil)
            }
        }
        touch(url)
        return cache[url] ?? s
    }

    /// 视频各帧在轨道时间上的起点（升序）：渲染缓存把段的切点挪到源片的帧上用。第一次要时读样本表（不读媒体数据，
    /// 10 分钟 30 帧约一万八千个数），之后按文件身份缓存；打开素材（组装、预览）不读它。编辑表不是一段 1 倍速、
    /// 读不出样本表时为 nil。第一项是第一个显示出来的帧的起点（firstFrame），前面剪掉的帧不在表里。时间刻度不整除
    /// flick 时向上取整：切点落在帧里不到 1 flick，不会把前一帧的一丝截进来。
    public func frameStarts(_ url: URL, version: String? = nil) async throws -> [Ticks]? {
        let src = try await source(url, version: version)
        let id = ObjectIdentifier(src.asset)
        if let hit = starts[url], hit.asset == id { return hit.table }
        var table: [Ticks]?
        if let video = src.video, let t = try? await SampleTable.load(video) {
            let up = { CMTimeConvertScale($0, timescale: MediaTime.timescale, method: .roundTowardPositiveInfinity) }
            let ticks = t.frames.map { up($0.pts) }
            if ticks.allSatisfy(\.isNumeric) {
                table = ticks.map(\.value).sorted()
                // 从第一个显示出来的帧起：编辑表把开头几帧剪掉时，它们不出画面，不算帧边界。
                if let first = src.firstFrame.map({ up($0.start) }), first.isNumeric {
                    table = [first.value] + table!.filter { $0 > first.value }
                }
            }
        }
        if let now = cache[url], ObjectIdentifier(now.asset) == id { starts[url] = (id, table) }
        return table
    }

    /// 第一个非空编辑里最先显示的那一帧（按样本表，不读媒体数据）。
    private func firstFrame(_ track: AVAssetTrack) async throws -> CMTimeRange? {
        let (segments, cursors) = try await track.load(.segments, .canProvideSampleCursors)
        guard cursors, let edit = segments.first(where: { !$0.isEmpty })?.timeMapping,
              let cursor = track.makeSampleCursor(presentationTimeStamp: edit.source.start) else { return nil }
        let pts = cursor.presentationTimeStamp, duration = cursor.currentSampleDuration
        guard pts.isNumeric, duration.isNumeric, duration > .zero else { return nil }
        let from = max(pts, edit.source.start), to = min(pts + duration, edit.source.end)
        guard to > from else { return nil }
        return CMTimeRange(start: edit.target.start + (from - edit.source.start), end: edit.target.start + (to - edit.source.start))
    }

    /// 轨道时间 `t` 处显示的那一帧在轨道时间上的起止（起点不晚于 t 的最后一帧，到按显示顺序的下一帧起点），限在那段
    /// 编辑里。样本游标直接定位，不走整张样本表（停帧用，组装时只要一帧）。编辑表不是一段 1 倍速、没有游标时为 nil。
    static func frame(at t: CMTime, in track: AVAssetTrack) async throws -> CMTimeRange? {
        let (segments, cursors) = try await track.load(.segments, .canProvideSampleCursors)
        let edits = segments.filter { !$0.isEmpty }.map(\.timeMapping)
        guard cursors, edits.count == 1, edits[0].source.duration == edits[0].target.duration else { return nil }
        let edit = edits[0], shift = edit.target.start - edit.source.start
        guard let cursor = track.makeSampleCursor(presentationTimeStamp: t - shift) else { return nil }
        let start = cursor.presentationTimeStamp, duration = cursor.currentSampleDuration
        let end = cursor.stepInPresentationOrder(byCount: 1) == 1 ? cursor.presentationTimeStamp : start + duration
        guard start.isNumeric, end.isNumeric else { return nil }
        let from = max(start, edit.source.start), to = min(end, edit.source.end)
        return to > from ? CMTimeRange(start: from + shift, end: to + shift) : nil
    }

    private func touch(_ url: URL) {
        recent.removeAll { $0 == url }
        recent.append(url)
    }

    /// 音频包的时长超过一包应有的采样数，多出来的部分就是空洞。编辑表不是一段 1 倍速时不处理（返回空）。
    private func audioGaps(_ track: AVAssetTrack) async throws -> [CMTimeRange] {
        let (formats, segments) = try await track.load(.formatDescriptions, .segments)
        guard let fd = formats.first, let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fd)?.pointee,
              asbd.mFramesPerPacket > 0, asbd.mSampleRate > 0 else { return [] }
        let edits = segments.filter { !$0.isEmpty }
        guard edits.count == 1, edits[0].timeMapping.source.duration == edits[0].timeMapping.target.duration,
              let cursor = track.makeSampleCursorAtFirstSampleInDecodeOrder() else { return [] }
        let shift = edits[0].timeMapping.target.start - edits[0].timeMapping.source.start
        let packet = CMTime(value: CMTimeValue(asbd.mFramesPerPacket), timescale: CMTimeScale(asbd.mSampleRate))
        let slack = CMTime(value: 1, timescale: CMTimeScale(asbd.mSampleRate))   // 一个采样以内不算
        var gaps: [CMTimeRange] = []
        repeat {
            let d = cursor.currentSampleDuration
            if d > packet + slack {
                let start = cursor.presentationTimeStamp + shift + packet
                gaps.append(CMTimeRange(start: start, duration: d - packet))
            }
        } while cursor.stepInDecodeOrder(byCount: 1) == 1
        return gaps
    }
}

extension SourceMedia {
    /// 合成里怎么放源片 [start, end) 的音频，才能让空洞之后的声音落在它的包时间戳上：
    /// 返回若干（源片区间，相对片段起点的位置）。
    ///
    /// 系统按合成描述解码时，一段之内跨过空洞会把空洞吃掉（后面的采样接着出）；而从紧挨空洞之后开读又会多裁采样
    /// （实测从空洞末尾开读，声音晚 1024 个采样）。稳定的做法是：在空洞处切开，下一段从**空洞起点**开读——
    /// 读出来的正好是空洞之后的声音——放到空洞**终点**对应的位置；两段之间留空（静音）。
    /// 代价：每个空洞之前那个包被裁掉一部分，空洞前多出 10–21 毫秒静音（实测，48k AAC）。音画同步不漂。
    func audioPieces(_ range: CMTimeRange) -> [(source: CMTimeRange, offset: CMTime)] {
        var out: [(source: CMTimeRange, offset: CMTime)] = []
        var real = range.start    // 时间线上（按包时间戳）已经摆到哪
        var read = range.start    // 从哪儿开读，读出来的第一个采样就是 real 处的声音
        for g in audioGaps where g.end > real && g.start < range.end {
            if g.start > real {
                out.append((CMTimeRange(start: read, duration: g.start - real), real - range.start))
            }
            real = g.end
            read = g.start
        }
        if real < range.end {
            out.append((CMTimeRange(start: read, duration: range.end - real), real - range.start))
        }
        return out
    }
}
