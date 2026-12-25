// 音量：片段的增益只在 `Volume.gain(at:)` 算，导出逐样本乘、预览的处理插头都调它。倍数 = Clip.value(.volume,
// at: 素材时间) / 1000（1000 原样，0 静音，4000 约 +12 dB；插值在内核一处）。没有音量关键帧的片段整段一个倍数。
//
// 转场的交叉淡化也乘在这个倍数上：窗口照 `Document.transitionWindow`（和画面同一个），不另算。等功率曲线：本片
// sin(p·π/2) 淡入、前片 cos(p·π/2) 淡出（p 是窗口里走过的比例），两片的平方和总是 1。剪辑里转场两边多半是不同
// 镜头的声音（不相关），按功率加响度不掉；线性（两片倍数之和为 1）在窗口中间会凹下去约 3 dB。同一段声音接自己
// （相关）时等功率中间会鼓起约 3 dB，这种少见。窗口外乘 1，和没有转场逐样本一样。片段的声音怎么摆（前后余量、
// A/B 两道）在 `Sounding`，预览、导出都照它。
//
// 预览：AVAudioMix 的音量最大到 1、斜坡也对不上关键帧的曲线，所以不用它调音量。调过音量或带淡化的那条合成音轨挂
// 一个 MTAudioProcessingTap（系统只给经 AVAudioMix 的输入参数挂），播放器取音频时按合成时间找到片段，乘同一个倍数。
// 都没有的轨不挂，播放和以前一样。
import AVFoundation
import CoreMedia
import Foundation
import Kernel
import MediaToolbox

/// 一个片段的音量，按时间线上的采样号（`rate` 每秒）取倍数。
struct Volume: Sendable {
    let clip: Clip
    let rate: Double
    /// 没有音量关键帧时整段的倍数。
    private let fixed: Float?
    /// 淡入、淡出的窗口（时间线上的采样号，[a, b)）。
    private let fadeIn: (a: Int64, b: Int64)?, fadeOut: (a: Int64, b: Int64)?

    init(_ clip: Clip, rate: Double, fadeIn: Range<Ticks>? = nil, fadeOut: Range<Ticks>? = nil) {
        self.clip = clip
        self.rate = rate
        fixed = clip.keys[.volume].isEmpty ? Float(clip.volume) / 1000 : nil
        func samples(_ r: Range<Ticks>) -> (a: Int64, b: Int64) {
            let s = { (t: Ticks) in Int64((Double(t) * rate / Double(TimeBase.perSecond)).rounded()) }
            return (s(r.lowerBound), max(s(r.lowerBound) + 1, s(r.upperBound)))
        }
        self.fadeIn = fadeIn.map(samples)
        self.fadeOut = fadeOut.map(samples)
    }

    /// 动过音量（不是整段 1000）。
    static func changed(_ clip: Clip) -> Bool { !clip.keys[.volume].isEmpty || clip.volume != 1000 }

    /// 时间线第 `n` 个采样处的倍数：音量乘上淡化。
    func gain(at n: Int64) -> Float {
        let f = fade(at: n)
        guard let fixed else {
            let t = Ticks((Double(n) * Double(TimeBase.perSecond) / rate).rounded())
            return Float(clip.value(.volume, at: clip.sourceTime(atTimeline: t)) / 1000) * f
        }
        return f == 1 ? fixed : fixed * f
    }

    /// 第 `n` 个采样处的淡化（见文件头）：淡入窗口前是 0，淡出窗口后是 0，窗口外是 1。
    func fade(at n: Int64) -> Float {
        var f = 1.0
        if let w = fadeIn, n < w.b { f *= n < w.a ? 0 : sin(.pi / 2 * Double(n - w.a) / Double(w.b - w.a)) }
        if let w = fadeOut, n >= w.a { f *= n >= w.b ? 0 : cos(.pi / 2 * Double(n - w.a) / Double(w.b - w.a)) }
        return Float(f)
    }

    /// `frames` 帧、每帧 `channels` 个交错的浮点，第 0 帧是时间线第 `n` 个采样：乘上倍数加到 `dst` 上。
    func add(_ src: UnsafePointer<Float>, to dst: UnsafeMutablePointer<Float>, frames: Int, channels: Int, from n: Int64) {
        for i in 0..<frames {
            let g = gain(at: n + Int64(i))
            for c in 0..<channels { dst[i * channels + c] += src[i * channels + c] * g }
        }
    }
}

/// 片段的声音摆在时间线上哪儿：片段本身那截，加上转场窗口要的前后余量，带着淡入、淡出的窗口。预览、导出都照它摆、
/// 照它的 `volume` 乘。余量只在素材够时加（内核标了停帧的那边不加，没有声音可接，那截就是静音）。
struct Sounding: Sendable {
    let clip: Clip
    let lead: Ticks, tail: Ticks
    let fadeIn: Range<Ticks>?, fadeOut: Range<Ticks>?

    var start: Ticks { clip.start - lead }
    var end: Ticks { clip.end + tail }
    var faded: Bool { fadeIn != nil || fadeOut != nil }

    func volume(rate: Double) -> Volume { Volume(clip, rate: rate, fadeIn: fadeIn, fadeOut: fadeOut) }

    /// 要放的几截（素材上的起止、时间线上的起点）。前余量单独一截：导出一截一个解码器，从截的起点前开解，从哪儿开解
    /// 会影响解出来的声音（PNS 这类带随机数的编码段），片段本身要和没有转场时从同一处开解。后余量接在片段本身后面
    /// 接着读，开解的地方不变。
    var pieces: [(from: Ticks, to: Ticks, at: Ticks)] {
        let body = (from: clip.sourceIn, to: clip.sourceOut + tail, at: clip.start)
        return lead > 0 ? [(clip.sourceIn - lead, clip.sourceIn, start), body] : [body]
    }

    /// 一条轨道上有素材的片段，按起点分成几道：窗口里前片、本片叠着，前一道没放完就放下一道（A/B，先到先用，和画面
    /// 一样）。没有转场的轨道只有一道。
    static func lanes(_ track: Track, in doc: Document) -> [[Sounding]] {
        let clips = track.mediaClips.sorted { $0.start < $1.start }
        let windows = clips.map { $0.transition == nil ? nil : doc.transitionWindow(clip: $0.id) }
        var lanes: [[Sounding]] = []
        for (k, clip) in clips.enumerated() {
            let w = windows[k], next = k + 1 < clips.count ? windows[k + 1] : nil
            let out = next?.previous?.id == clip.id ? next : nil   // 后一片的窗口从本片淡出
            let s = Sounding(clip: clip, lead: w.map { $0.previous == nil || $0.clipHolds ? 0 : clip.start - $0.range.lowerBound } ?? 0,
                             tail: out.map { $0.previousHolds ? 0 : $0.range.upperBound - clip.end } ?? 0,
                             fadeIn: w?.range, fadeOut: out?.range)
            if let i = lanes.firstIndex(where: { $0.last!.end <= s.start }) { lanes[i].append(s) } else { lanes.append([s]) }
        }
        return lanes
    }
}

/// 一条合成音轨的处理插头：轨上调过音量、带淡化的片段，播放器取音频时乘上倍数。
final class VolumeTap: @unchecked Sendable {
    private let clips: [Sounding]
    /// 处理格式（prepare 时系统给，process 之前一定先到）。
    private var format = AudioStreamBasicDescription()
    private var volumes: [(start: Int64, end: Int64, volume: Volume)] = []

    private init(_ clips: [Sounding]) { self.clips = clips }

    /// 轨上的片段都没动过音量、也没有淡化时不挂（nil）。
    static func parameters(for track: AVAssetTrack, clips: [Sounding]) -> AVAudioMixInputParameters? {
        guard clips.contains(where: { $0.faded || Volume.changed($0.clip) }) else { return nil }
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: UnsafeMutableRawPointer(Unmanaged.passRetained(VolumeTap(clips)).toOpaque()),
            init: { _, info, storage in storage.pointee = info },
            finalize: { tap in Unmanaged<VolumeTap>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release() },
            prepare: { tap, _, format in VolumeTap.of(tap).prepare(format.pointee) },
            unprepare: nil,
            process: { tap, frames, _, buffers, framesOut, flagsOut in
                var range = CMTimeRange()
                guard MTAudioProcessingTapGetSourceAudio(tap, frames, buffers, flagsOut, &range, framesOut) == noErr else { return }
                VolumeTap.of(tap).apply(UnsafeMutableAudioBufferListPointer(buffers), frames: Int(framesOut.pointee), at: range.start)
            })
        var tap: MTAudioProcessingTap?
        guard MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PreEffects, &tap) == noErr,
              let tap else { return nil }
        let p = AVMutableAudioMixInputParameters(track: track)
        p.audioTapProcessor = tap
        return p.copy() as? AVAudioMixInputParameters
    }

    private static func of(_ tap: MTAudioProcessingTap) -> VolumeTap {
        Unmanaged<VolumeTap>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
    }

    private func prepare(_ format: AudioStreamBasicDescription) {
        self.format = format
        let rate = format.mSampleRate
        func sample(_ t: Ticks) -> Int64 { Int64((Double(t) * rate / Double(TimeBase.perSecond)).rounded()) }
        volumes = clips.map { (sample($0.start), sample($0.end), $0.volume(rate: rate)) }
    }

    /// 浮点的才乘（系统给的处理格式是 32 位浮点分声道）。
    private func apply(_ buffers: UnsafeMutableAudioBufferListPointer, frames: Int, at time: CMTime) {
        guard time.isNumeric, format.mFormatFlags & kAudioFormatFlagIsFloat != 0, format.mBitsPerChannel == 32 else { return }
        let n0 = CMTimeConvertScale(time, timescale: Int32(format.mSampleRate), method: .roundHalfAwayFromZero).value
        for (start, end, volume) in volumes where start < n0 + Int64(frames) && end > n0 {
            let a = Int(max(start, n0) - n0), b = Int(min(end, n0 + Int64(frames)) - n0)
            for buffer in buffers {
                guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
                let ch = Int(buffer.mNumberChannels)
                for i in a..<b {
                    let g = volume.gain(at: n0 + Int64(i))
                    for c in 0..<ch { data[i * ch + c] *= g }
                }
            }
        }
    }
}
