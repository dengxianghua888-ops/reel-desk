// 导出成片的两种校验：系统框架能不能打开、时长和音画长度对不对；ffmpeg 逐帧校验（Support/check_export.py）。
import AVFoundation
import CoreMedia
import Foundation
import Kernel
import Media
import Testing

/// check_export.py 的输出里用得到的部分。
struct CheckReport: Decodable {
    struct Window: Decodable {
        let at: Double
        let frames: Int
        let black: Int?
        let dup: Int?
        let missing: Int?
        let mismatch: Int?
        let max_mad: Double?
    }

    struct Audio: Decodable {
        let length_diff_ms: Double
        let align_offset_samples: Int
        let snr_db_median: Double
        let snr_db_min_body_audible: Double?
        let longest_zero_run_ms: Double
    }

    let expected_frames: Int
    let frames: Int
    let missing_frames: Int
    let extra_frames: Int
    let dup_timestamps: Int
    let max_pts_err_ms: Double
    let windows: [Window]
    let audio: Audio
}

/// 用 ffmpeg 校验成片：成片由源片的 `pieces`（秒）按顺序接成。
func ffmpegCheck(_ output: URL, source: URL, pieces: [(Double, Double)]) async throws -> CheckReport {
    let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("check_export.py")
    let spec = pieces.map { "\($0.0)-\($0.1)" }.joined(separator: ",")
    let json = try await run(Env.python, [script.path, output.path, source.path, "--pieces", spec])
    return try JSONDecoder().decode(CheckReport.self, from: json)
}

/// 每个接缝（加首尾）前后各 0.4 秒：0 黑帧、0 重复帧、0 解不出；`exact` 时再要求画面和源片对得上（纯剪切）。
func expectCleanJoins(_ r: CheckReport, exact: Bool, sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(r.missing_frames == 0 && r.extra_frames == 0 && r.dup_timestamps == 0,
            "帧时间戳：应有 \(r.expected_frames)，实有 \(r.frames)，缺 \(r.missing_frames)，多 \(r.extra_frames)，重复 \(r.dup_timestamps)",
            sourceLocation: sourceLocation)
    for w in r.windows where w.frames > 0 {
        #expect(w.black == 0 && w.dup == 0 && w.missing == 0, "\(w.at) 秒处：黑 \(w.black ?? -1)、重复 \(w.dup ?? -1)、解不出 \(w.missing ?? -1)",
                sourceLocation: sourceLocation)
        if exact { #expect(w.mismatch == 0, "\(w.at) 秒处画面对不上（最大平均差 \(w.max_mad ?? -1)）", sourceLocation: sourceLocation) }
    }
}

/// 音频照验证五的判据：总长差 ≤ 25 毫秒，没有 1 毫秒以上的多余全零，原声听得见的每 10 毫秒窗信噪比 ≥ 20 dB。
func expectAudioInPlace(_ a: CheckReport.Audio, sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(abs(a.length_diff_ms) <= 25, "音频总长差 \(a.length_diff_ms) 毫秒", sourceLocation: sourceLocation)
    #expect(a.longest_zero_run_ms < 1, "多出 \(a.longest_zero_run_ms) 毫秒全零", sourceLocation: sourceLocation)
    #expect((a.snr_db_min_body_audible ?? 0) >= 20, "最差的窗 \(a.snr_db_min_body_audible ?? -1) dB（中位 \(a.snr_db_median)）",
            sourceLocation: sourceLocation)
}

/// 系统框架打开成片：能播、时长对、音画一样长，视频从头解到尾帧数对。
func expectPlayable(_ url: URL, duration: Double, frames: Int, hasAudio: Bool = true,
                    sourceLocation: SourceLocation = #_sourceLocation) async throws {
    let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
    let (playable, total) = try await asset.load(.isPlayable, .duration)
    #expect(playable, sourceLocation: sourceLocation)
    #expect(abs(total.seconds - duration) < 0.001, "成片 \(total.seconds) 秒，应为 \(duration)", sourceLocation: sourceLocation)
    let video = try #require(try await asset.loadTracks(withMediaType: .video).first, sourceLocation: sourceLocation)
    let videoRange = try await video.load(.timeRange)
    #expect(abs(videoRange.duration.seconds - duration) < 0.001, sourceLocation: sourceLocation)
    if hasAudio {
        let audio = try #require(try await asset.loadTracks(withMediaType: .audio).first, sourceLocation: sourceLocation)
        let audioRange = try await audio.load(.timeRange)
        #expect(abs(audioRange.duration.seconds - videoRange.duration.seconds) < 0.001,
                "音频 \(audioRange.duration.seconds) 秒，画面 \(videoRange.duration.seconds) 秒", sourceLocation: sourceLocation)
    }
    let reader = try AVAssetReader(asset: asset)
    let provider = reader.outputProvider(for: AVAssetReaderTrackOutput(
        track: video, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]))
    try reader.start()
    var decoded = 0
    while let sample = try await provider.next() {
        try #require(sample.withUnsafeSampleBuffer { CMSampleBufferGetImageBuffer($0) != nil }, sourceLocation: sourceLocation)
        decoded += 1
    }
    #expect(reader.status == .completed, sourceLocation: sourceLocation)
    #expect(decoded == frames, "系统解出 \(decoded) 帧，应为 \(frames)", sourceLocation: sourceLocation)
    if FileManager.default.isExecutableFile(atPath: Env.ffmpeg) {
        try await run(Env.ffmpeg, ["-nostdin", "-v", "error", "-i", url.path, "-map", "0:v:0",
                                   "-fps_mode", "passthrough", "-enc_time_base", "demux", "-f", "null", "-"],
                      requireSilentStderr: true)
    } else {
        print("跳过 ffmpeg 视频逐帧检查：\(Env.ffmpeg) 不可执行")
    }
}

/// 线程安全地记下进度回调。
final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Double] = []
    var all: [Double] { lock.withLock { values } }
    func add(_ v: Double) { lock.withLock { values.append(v) } }
}
