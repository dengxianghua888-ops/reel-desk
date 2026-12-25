// 读回：把合成描述或成片里的音频解成单声道浮点 PCM，检查采样摆的位置对不对。
import AVFoundation
import CoreMedia
import Foundation
import Kernel
import Media

/// 合成（或任意素材）音频在 [start, end) 秒解成 48k 单声道 32 位浮点。
func decodeAudio(_ asset: AVAsset, mix: AVAudioMix?, start: Double, end: Double) async throws -> [Float] {
    let tracks = try await asset.loadTracks(withMediaType: .audio)
    let reader = try AVAssetReader(asset: asset)
    reader.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 48000),
                                   end: CMTime(seconds: end, preferredTimescale: 48000))
    let settings: [String: any Sendable] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 1,
                                            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
                                            AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false]
    let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: settings)
    output.audioMix = mix
    let provider = reader.outputProvider(for: output)
    try reader.start()
    var pcm: [Float] = []
    while let buffer = try await provider.next() {
        buffer.withUnsafeSampleBuffer { sb in
            guard let block = CMSampleBufferGetDataBuffer(sb) else { return }
            let n = CMBlockBufferGetDataLength(block) / 4
            var chunk = [Float](repeating: 0, count: n)
            chunk.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: n * 4, destination: $0.baseAddress!) }
            pcm += chunk
        }
    }
    return pcm
}

/// 拿一段已知是 440 Hz 正弦的采样，最小二乘拟合出 a·sin + b·cos（`t0` 是第一个采样对应的正弦时间，秒）。
func fitSine(_ x: ArraySlice<Float>, t0: Double, hz: Double = 440) -> (Double, Double) {
    var ss = 0.0, cc = 0.0, sc = 0.0, xs = 0.0, xc = 0.0
    for (i, v) in x.enumerated() {
        let w = 2 * Double.pi * hz * (t0 + Double(i) / 48000)
        let s = sin(w), c = cos(w)
        ss += s * s; cc += c * c; sc += s * c; xs += Double(v) * s; xc += Double(v) * c
    }
    let det = ss * cc - sc * sc
    return ((xs * cc - xc * sc) / det, (xc * ss - xs * sc) / det)
}

/// 信噪比（dB）：采样对 a·sin + b·cos 的残差。
func sineSNR(_ x: ArraySlice<Float>, t0: Double, fit: (Double, Double), hz: Double = 440) -> Double {
    var sig = 0.0, err = 0.0
    for (i, v) in x.enumerated() {
        let w = 2 * Double.pi * hz * (t0 + Double(i) / 48000)
        let ref = fit.0 * sin(w) + fit.1 * cos(w)
        sig += ref * ref
        err += (Double(v) - ref) * (Double(v) - ref)
    }
    return 10 * log10(sig / max(err, 1e-12))
}

/// 合成音频的一段（合成时间 [from, to) 秒，从 `pcm` 的 0 点 = 合成时间 `origin` 算起）。
func window(_ pcm: [Float], origin: Double, from: Double, to: Double) -> ArraySlice<Float> {
    let a = max(0, Int(((from - origin) * 48000).rounded()))
    let b = min(pcm.count, Int(((to - origin) * 48000).rounded()))
    return pcm[a..<max(a, b)]
}
