// 导出：内核 Document → 成片文件。能纯剪切就纯剪切（码流直通，只重编切点到下一个关键帧），
// 不能就重编码到 1080p 以内，优先 HEVC。音频总是按时间线解成 PCM、按时间戳摆好、连续编一次 AAC。
//
// - 调用方给输出路径；文件已存在就报错，不覆盖；是素材文件就拒绝。成片先写进输出目录里的私有目录，写完原子地挪过去，
//   出错、取消只删私有目录，输出路径上的东西不碰（见 ExportTarget.swift）。
// - 进度回调给 0…1（按成片时间，至少每 1% 一次，结束给 1）。
// - 取消：取消调用 export 的那个任务。读写马上停，写了一半的文件删掉，抛 CancellationError。
// - 边读边写，内存不随片长涨（验证五：1 分钟和 10 分钟同一量级）。
// - 要走合成器的（多轨叠放、标题、片段摆放、大小和画布不一样）走重编码，画面由合成器出（见 Compositor.swift）。
// - 带渲染缓存（`cache`）时重编码按段走：命中的段原样拷，没命中的当场渲（见 SegmentRender.swift）。导出不往缓存里写。
import AVFoundation
import CoreMedia
import Foundation
import Kernel

public struct ExportOptions: Sendable {
    public enum Mode: String, Sendable {
        /// 能纯剪切就纯剪切，不能就重编码。
        case auto
        /// 只纯剪切，不能就报错。
        case passthrough
        /// 一律重编码。
        case transcode
    }

    public var mode: Mode
    /// 重编码时缩进这个框（横竖都行），不放大。
    public var maxLongSide: Int
    public var maxShortSide: Int
    /// 重编码的视频码率。
    public var videoBitRate: Int
    public var audioBitRate: Int
    /// 只走管线不写盘（计时用，分清盘慢还是管线慢）：读、解、编、改时间戳都照做，样本交给空接收器，不建文件。
    /// 结果的 bytes 是交给写入端的样本字节数（视频是码流，音频是编码前的 PCM）。
    public var discardOutput = false

    /// 预设名 → 选项（给 Agent 的导出工具用）：nil 或 "auto" 自动，"passthrough" 只纯剪切，"hevc-1080p" 一律重编码。
    /// 不认识的名字返回 nil。
    public static func preset(_ name: String?) -> ExportOptions? {
        switch name {
        case nil, "auto": ExportOptions()
        case "passthrough": ExportOptions(mode: .passthrough)
        case "hevc-1080p": ExportOptions(mode: .transcode)
        default: nil
        }
    }

    public static let presetNames = ["auto", "passthrough", "hevc-1080p"]

    public init(mode: Mode = .auto, maxLongSide: Int = 1920, maxShortSide: Int = 1080,
                videoBitRate: Int = 7_000_000, audioBitRate: Int = 160_000) {
        self.mode = mode
        self.maxLongSide = maxLongSide
        self.maxShortSide = maxShortSide
        self.videoBitRate = videoBitRate
        self.audioBitRate = audioBitRate
    }
}

public struct ExportSummary: Sendable, Equatable {
    public enum Path: String, Sendable {
        case passthrough
        case transcode
    }

    public let path: Path
    /// 改用重编码、不同视频编码或 AAC 码率的原因。
    public let note: String?
    /// 成片的视频编码四字码，没有画面时为 nil。
    public let videoCodec: String?
    public let duration: Ticks
    public let videoFrames: Int
    /// 重编的帧：纯剪切是各段的头，重编码是全部（带渲染缓存时不算从缓存拷来的段）。
    public let reencodedFrames: Int
    public let audioSamples: Int64
    /// 成片文件大小。
    public let bytes: Int64
    /// 按下到写完的用时。
    public let seconds: Double
}

public final class Exporter: Sendable {
    private let builder: CompositionBuilder
    private let makeEncoder: @Sendable (HardwareEncoder.Config) throws -> HardwareEncoder

    /// `catalog` 可以和组装、预览共用。
    public convenience init(catalog: SourceCatalog = SourceCatalog()) {
        self.init(catalog: catalog, makeEncoder: HardwareEncoder.init)
    }

    init(catalog: SourceCatalog = SourceCatalog(),
         makeEncoder: @escaping @Sendable (HardwareEncoder.Config) throws -> HardwareEncoder) {
        builder = CompositionBuilder(catalog: catalog)
        self.makeEncoder = makeEncoder
    }

    /// `cache` 是这个作品的渲染缓存：重编码时按段查，命中的段原样拷进成片，不重编（见 SegmentRender.swift）。导出不往里写。
    public func export(_ doc: Document, to url: URL, options: ExportOptions = .init(), cache: RenderCache? = nil,
                       progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> ExportSummary {
        let started = DispatchTime.now().uptimeNanoseconds
        if !options.discardOutput { try ExportTarget.check(url, doc: doc) }
        if options.mode == .passthrough, let reason = ExportPlanner.compositionReason(doc) {
            throw MediaError.unsupported("纯剪切：\(reason)")
        }
        let timeline = try await builder.build(doc)
        guard timeline.duration > 0 else { throw MediaError.invalid("时间线是空的") }
        let locator = builder.locator
        let source: (String) async throws -> SourceMedia = { try await locator.source($0, in: doc) }
        var route = try await ExportPlanner.route(doc, timeline: timeline, options: options, source: source)
        let audioSpec = try await audioSpec(timeline, in: doc, source: source)
        let audioEncoding = try audioSpec.map { try AACEncoding($0, requested: options.audioBitRate) }
        let audioPlan = try await audioPlan(doc, spec: audioSpec, source: source)
        let gate = ProgressGate(total: MediaTime.cmTime(timeline.duration), report: progress)
        var rejections: [String] = []
        let (fed, bytes): (Fed, Int64)
        while true {
            let prepared = try prepareTranscode(&route, options: options, rejections: &rejections)
            let compatibleCache: RenderCache? = if case .transcode(_, _, true) = route, rejections.isEmpty { cache } else { nil }
            do {
                (fed, bytes) = try await write(timeline, doc: doc, to: url, route: route, audio: audioEncoding,
                                               audioPlan: audioPlan, cache: compatibleCache, discard: options.discardOutput,
                                               gate: gate, prepared: compatibleCache == nil ? prepared : nil)
                break
            } catch let error as CutIncompatible {
                guard options.mode == .auto else { throw MediaError.unsupported("纯剪切：\(error.reason)") }
                // 写入端已清理未发布的成片，重试时复用同一份时间线和音频计划。
                route = ExportPlanner.transcode(timeline, options: options,
                                                note: "纯剪切：\(error.reason)，改用整段重编码", useCache: false)
            }
        }
        gate.finish()
        let path: ExportSummary.Path
        let videoNote: String?
        let videoCodec: String?
        switch route {
        case .cut(let format, _): (path, videoNote, videoCodec) = (.passthrough, nil, MediaProbe.fourCC(format.codec))
        case .transcode(let spec, let why, _):
            (path, videoNote, videoCodec) = (.transcode, why, spec.map { MediaProbe.fourCC($0.codec) })
            if !rejections.isEmpty, let spec, let videoCodec {
                rejections.append("改用 \(videoCodec) \(spec.width)×\(spec.height) \(spec.tenBit ? 10 : 8) 位")
            }
        }
        let notes = [videoNote].compactMap { $0 } + rejections + [audioEncoding?.note].compactMap { $0 }
        return ExportSummary(path: path, note: notes.isEmpty ? nil : notes.joined(separator: "。"), videoCodec: videoCodec,
                             duration: timeline.duration, videoFrames: fed.frames, reencodedFrames: fed.reencoded,
                             audioSamples: fed.samples, bytes: bytes,
                             seconds: Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9)
    }

    // 先确定重编码格式再开写入端，避免在添加音频包时才处理硬件对格式的拒绝。
    private func prepareTranscode(_ route: inout ExportRoute, options: ExportOptions,
                                  rejections: inout [String]) throws -> HardwareEncoder? {
        guard case .transcode(let original?, let note, let useCache) = route else { return nil }
        let retry = TranscodeRetry(original: original, options: options)
        var spec = original
        while true {
            try Task.checkCancellation()
            do {
                let encoder = try makeEncoder(spec.encoderConfig)
                route = .transcode(spec, note: note, useCache: useCache)
                return encoder
            } catch let error as HardwareEncoder.FormatRejection {
                rejections.append(error.description)
                guard let next = retry.next(after: spec) else {
                    throw MediaError.unsupported(rejections.joined(separator: "。"))
                }
                spec = next
            }
        }
    }

    private func write(_ timeline: ComposedTimeline, doc: Document, to url: URL, route: ExportRoute, audio audioEncoding: AACEncoding?,
                       audioPlan: AudioPlan, cache: RenderCache?, discard: Bool, gate: ProgressGate,
                       prepared: HardwareEncoder?) async throws -> (Fed, Int64) {
        let fileType: AVFileType = ["mp4", "m4v"].contains(url.pathExtension.lowercased()) ? .mp4 : .mov
        let target = discard ? nil : try ExportTarget.stage(url)
        let locator = builder.locator
        defer { target?.discard() }   // 成功时成片已挪走，删的是空目录；失败、取消时连半截文件一起删，输出路径不碰
        var writer: AVAssetWriter?
        if let target {
            do { writer = try AVAssetWriter(outputURL: target.file, fileType: fileType) } catch {
                throw MediaError.failed("建不了输出文件：\(error.localizedDescription)")
            }
        }
        let videoInput: AVAssetWriterInput? = switch route {
        case .cut(let format, _): makeVideoInput(hint: format.hint, transform: format.transform, fileType: fileType)
        case .transcode(let spec?, _, _): makeVideoInput(hint: try Self.videoHint(spec), transform: spec.transform, fileType: fileType)
        case .transcode(nil, _, _): nil
        }
        let discarded = (video: NullSink(), audio: NullSink())
        let video = videoInput.map { input -> Handoff<SampleReceiver> in
            Handoff(value: writer.map { $0.inputReceiver(for: input) } ?? discarded.video)
        }
        if let writer, let audioEncoding, !writer.canApply(outputSettings: audioEncoding.settings, forMediaType: .audio) {
            throw MediaError.unsupported("容器 \(url.pathExtension) 不接受 \(audioEncoding.description)")
        }
        let audio = audioEncoding.map { encoding -> Handoff<SampleReceiver> in
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: encoding.settings)
            return Handoff(value: writer.map { $0.inputReceiver(for: input) } ?? discarded.audio)
        }
        if let writer {
            do { try writer.start() } catch { throw MediaError.failed("开写失败：\(error.localizedDescription)") }
            writer.startSession(atSourceTime: .zero)
        }

        let guardian = WriterGuard(writer)
        var fed = Fed()
        do {
            fed = try await withTaskCancellationHandler {
                try await withThrowingTaskGroup(of: Fed.self) { group in
                    if let video {
                        group.addTask {
                            switch route {
                            case .cut(let format, let pieces):
                                let (frames, heads) = try await feedCut(pieces, format: format, into: video.value,
                                                                        progress: gate, makeEncoder: self.makeEncoder)
                                return Fed(frames: frames, reencoded: heads)
                            case .transcode(let spec?, _, _):
                                if let cache {
                                    let (frames, rendered) = try await feedSegments(timeline, doc: doc, spec: spec, cache: cache,
                                                                                    locator: locator, into: video.value,
                                                                                    progress: gate)
                                    return Fed(frames: frames, reencoded: rendered)
                                }
                                let frames = try await feedTranscode(timeline, spec: spec, into: video.value, progress: gate,
                                                                     preparedEncoder: prepared)
                                return Fed(frames: frames, reencoded: frames)
                            case .transcode(nil, _, _):
                                return Fed()
                            }
                        }
                    }
                    if let audio, let audioEncoding {
                        let gateForAudio = video == nil ? gate : nil
                        group.addTask {
                            do {
                                return Fed(samples: try await feedAudio(timeline, plan: audioPlan, spec: audioEncoding.spec,
                                                                        into: audio.value, progress: gateForAudio))
                            } catch is CancellationError {
                                throw CancellationError()
                            } catch {
                                throw MediaError.failed("生成 \(audioEncoding.description) 音轨失败（\(error)）")
                            }
                        }
                    }
                    var all = Fed()
                    do {
                        for try await f in group { all.merge(f) }
                    } catch {
                        guardian.cancel()   // 另一路可能卡在等写入端，先停写入端它才能退出
                        throw error
                    }
                    return all
                }
            } onCancel: {
                guardian.cancel()
            }
            try Task.checkCancellation()
            if let writer {
                writer.endSession(atSourceTime: MediaTime.cmTime(timeline.duration))
                await writer.finishWriting()
                guard writer.status == .completed else {
                    throw MediaError.failed("写成片失败：\(writer.error?.localizedDescription ?? "状态 \(writer.status.rawValue)")")
                }
            }
            try target?.commit()
        } catch {
            guardian.cancel()
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
        let bytes = writer == nil ? discarded.video.bytes + discarded.audio.bytes
            : (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        return (fed, bytes)
    }

    /// 成片音频的格式：跟时间线上第一个有音频的片段走。时间线上没有音频就不建音轨。
    func audioSpec(_ timeline: ComposedTimeline, in doc: Document,
                   source: (String) async throws -> SourceMedia) async throws -> PCMSpec? {
        guard try await !timeline.composition.loadTracks(withMediaType: .audio).isEmpty else { return nil }
        for seg in timeline.segments where !doc.isStillAsset(seg.asset) {
            if let track = try await source(seg.asset).audio { return try await PCMSpec.from(track) }
        }
        return nil
    }

    /// 每条轨逐片段从源片读音频，带上片段的音量和淡化，照 `Sounding` 摆（有转场的轨分成 A/B 两道）；几道由
    /// feedAudio 自己混（ExportAudio.swift）。
    func audioPlan(_ doc: Document, spec: PCMSpec?,
                   source: (String) async throws -> SourceMedia) async throws -> AudioPlan {
        guard let spec else { return [] }
        var plan: AudioPlan = []
        for track in doc.tracks where !track.mediaClips.isEmpty {
            for lane in Sounding.lanes(track, in: doc) {
                var pieces: [AudioPiece] = []
                // 转场窗口由相邻的两片决定。等 Sounding 算好前后两边的淡化，再跳过静图自身的声音。
                for s in lane where !doc.isStillAsset(s.clip.asset) {
                    let src = try await source(s.clip.asset), volume = s.volume(rate: spec.rate)
                    for p in s.pieces {
                        pieces.append(AudioPiece(source: src, from: MediaTime.seconds(p.from), to: MediaTime.seconds(p.to),
                                                 start: spec.samples(MediaTime.seconds(p.at)),
                                                 end: spec.samples(MediaTime.seconds(p.at + p.to - p.from)), volume: volume))
                    }
                }
                if !pieces.isEmpty { plan.append(pieces) }
            }
        }
        return plan
    }

    private func makeVideoInput(hint: CMFormatDescription, transform: CGAffineTransform, fileType: AVFileType) -> AVAssetWriterInput {
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: hint)
        input.transform = transform
        if fileType == .mov { input.mediaTimeScale = 90_000 }   // 变帧的时间戳原样保留，不被 1/600 取整
        return input
    }

    /// 重编码输出的格式提示（只有编码和尺寸，参数集等编出来再说）。
    static func videoHint(_ spec: TranscodeSpec) throws -> CMFormatDescription {
        var fd: CMFormatDescription?
        let st = CMVideoFormatDescriptionCreate(allocator: nil, codecType: spec.codec, width: Int32(spec.width),
                                                height: Int32(spec.height), extensions: nil, formatDescriptionOut: &fd)
        guard st == noErr, let fd else { throw MediaError.failed("建输出格式失败（\(st)）") }
        return fd
    }
}

/// 两路各自数的东西，合起来进结果。
struct Fed: Sendable {
    var frames = 0
    var reencoded = 0
    var samples: Int64 = 0

    mutating func merge(_ o: Fed) {
        frames += o.frames
        reencoded += o.reencoded
        samples += o.samples
    }
}

/// 出错或取消时停写入端（只停一次）。卡在等写入端的那一路因此能退出。
final class WriterGuard: @unchecked Sendable {
    private let writer: AVAssetWriter?
    private let lock = NSLock()
    private var stopped = false

    init(_ writer: AVAssetWriter?) { self.writer = writer }

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped, let writer, writer.status == .writing else { return }
        stopped = true
        writer.cancelWriting()
    }
}

/// 进度：按成片时间算比例，至少涨 1% 才报一次，结束时报 1。
final class ProgressGate: @unchecked Sendable {
    private let total: Double
    private let report: @Sendable (Double) -> Void
    private let lock = NSLock()
    private var last = -1.0

    init(total: CMTime, report: @escaping @Sendable (Double) -> Void) {
        self.total = max(total.seconds, 1e-9)
        self.report = report
    }

    func reached(_ t: CMTime) {
        guard t.isNumeric else { return }   // 解码读出口给的时长可能是无效值，别让 NaN 把进度卡住
        let f = min(max(t.seconds / total, 0), 0.999)
        lock.lock()
        let go = f - last >= 0.01
        if go { last = f }
        lock.unlock()
        if go { report(f) }
    }

    func finish() {
        lock.lock()
        last = 1
        lock.unlock()
        report(1)
    }
}
