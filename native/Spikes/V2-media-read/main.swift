// V2 验证：原片直读。一个命令行程序，按子命令量五项，每次在新进程里跑，结果写 JSON。
//
//   v2probe open   <片子> [--evict] [--out 结果.json]       量一、量五
//   v2probe play   <片子> [--seconds 30] [--out …]          量二
//   v2probe scrub  <片子> [--seconds 5] [--out …]           量三
//   v2probe hdr    <片子> --at 秒 --ffmpeg 路径 --work 目录 --tag 名字 [--out …]   量四
//   v2probe frames <片子>                                   帧表概况（变帧、关键帧间隔）
//
// 命令行程序里不能用 Task {} 加信号量等主线程（会死锁）：用 Task.detached 加 RunLoop.main.run()，做完 exit(0)。
import AVFoundation
import Foundation

let args = Array(CommandLine.arguments.dropFirst())
func opt(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}
guard args.count >= 2 else {
    say("用法见 main.swift 开头")
    exit(64)
}
let mode = args[0], file = args[1]
let out = opt("--out")
let report = Report()
report["file"] = (file as NSString).lastPathComponent

Task.detached {
    switch mode {
    case "open":
        await runOpen(path: file, evict: args.contains("--evict"), report: report, out: out)
    case "play":
        await runPlay(path: file, seconds: Double(opt("--seconds") ?? "30") ?? 30, report: report, out: out)
    case "scrub":
        await runScrub(path: file, seconds: Double(opt("--seconds") ?? "5") ?? 5, report: report, out: out)
    case "hdr":
        guard let at = Double(opt("--at") ?? ""), let ff = opt("--ffmpeg"), let work = opt("--work") else {
            fail(report, out, "hdr 需要 --at --ffmpeg --work")
        }
        await runHDR(path: file, at: at, ffmpeg: ff, work: work, tag: opt("--tag") ?? "hdr", report: report, out: out)
    case "decode":
        // 解码器吞吐：从 60 秒起顺着解 300 帧（约 10 秒素材），不显示。用来解释播放和拖动的数字。
        let asset = AVURLAsset(url: URL(fileURLWithPath: file))
        guard let v = try? await asset.loadTracks(withMediaType: .video).first,
              let r = try? AVAssetReader(asset: asset) else { fail(report, out, "建读取器失败") }
        let o = AVAssetReaderTrackOutput(track: v, outputSettings: rawPixelAttrs)
        o.alwaysCopiesSampleData = false
        r.add(o)
        r.timeRange = CMTimeRange(start: CMTime(seconds: 60, preferredTimescale: 600), duration: CMTime(seconds: 11, preferredTimescale: 600))
        let t0 = now()
        r.startReading()
        var n = 0, tFirst = 0.0
        while n < 300, let sb = o.copyNextSampleBuffer() {
            if CMSampleBufferGetImageBuffer(sb) != nil { n += 1; if n == 1 { tFirst = msSince(t0) } }
        }
        let dt = now() - t0
        report["mode"] = "decode"
        report["frames"] = n
        report["first_frame_ms"] = tFirst
        report["decode_fps"] = Double(n) / dt
        report["reader_status"] = r.status.rawValue
        finish(report, out)
    case "diskprobe":
        // 静盘探针（主推 12-10 定）：在给定目录里 200 次 4 KB write+fsync，报中位。中位 ≤ 2 毫秒才算盘静。
        try? FileManager.default.createDirectory(atPath: file, withIntermediateDirectories: true)
        let path = file + "/diskprobe.bin"
        let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard fd >= 0 else { fail(report, out, "探针文件打不开") }
        var buf = [UInt8](repeating: 0xA5, count: 4096)
        var ts: [Double] = []
        for _ in 0..<200 {
            let t = now()
            _ = write(fd, &buf, 4096)
            fsync(fd)
            ts.append(msSince(t))
        }
        close(fd)
        unlink(path)
        report["mode"] = "diskprobe"
        report["median_ms"] = percentile(ts, 0.5)
        report["p90_ms"] = percentile(ts, 0.9)
        report["max_ms"] = ts.max() ?? -1
        finish(report, out)
    case "frames":
        let asset = AVURLAsset(url: URL(fileURLWithPath: file))
        guard let v = try? await asset.loadTracks(withMediaType: .video).first,
              let frames = try? await scanFrames(v) else { fail(report, out, "读不出帧表") }
        report["source_frames"] = frameStats(frames)
        report["cuts"] = cutsJSON(threeCutPlan(frames), frames)
        finish(report, out)
    default:
        fail(report, out, "不认识的子命令 \(mode)")
    }
}
RunLoop.main.run()
