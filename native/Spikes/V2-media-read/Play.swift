// 量二：三刀合成首尾相接，正常速度播 30 秒，统计实际出帧和掉帧，重点看刀口前后。
import AVFoundation
import CoreMedia
import Foundation

struct Got { let pts: Int64; let host: Double; let item: Int64 }

/// 1 毫秒一轮轮询视频输出，记录每一帧真正被取到（可以上屏）的时刻。轮询频率远高于帧率，
/// 所以这里漏掉的帧就是播放器没按时交出来的帧，不是轮询太慢。
final class FrameTap {
    private let output: AVPlayerItemVideoOutput
    private let lock = NSLock()
    private var got: [Got] = []
    private var stop = false
    init(_ output: AVPlayerItemVideoOutput) { self.output = output }

    func start() {
        let th = Thread { [self] in
            while true {
                lock.lock(); let s = stop; lock.unlock()
                if s { break }
                let host = CACurrentMediaTime()
                let it = output.itemTime(forHostTime: host)
                if output.hasNewPixelBuffer(forItemTime: it) {
                    var disp = CMTime.invalid
                    if output.copyPixelBuffer(forItemTime: it, itemTimeForDisplay: &disp) != nil, disp.isNumeric {
                        lock.lock(); got.append(Got(pts: ticks(disp), host: host, item: ticks(it))); lock.unlock()
                    }
                }
                usleep(1000)
            }
        }
        th.qualityOfService = .userInteractive
        th.start()
    }

    func finish() -> [Got] {
        lock.lock(); stop = true; let g = got; lock.unlock()
        return g
    }
    func snapshot() -> [Got] { lock.lock(); defer { lock.unlock() }; return got }
}

/// 期望帧和实际帧按 ±2 毫秒配对，返回没配上的期望帧。
func unmatched(_ expected: [Int64], _ delivered: [Int64], tol: Int64 = 180) -> [Int64] {
    var j = 0
    var miss: [Int64] = []
    for e in expected {
        while j < delivered.count && delivered[j] < e - tol { j += 1 }
        if j < delivered.count && abs(delivered[j] - e) <= tol { j += 1 } else { miss.append(e) }
    }
    return miss
}

func runPlay(path: String, seconds: Double, report: Report, out: String?) async {
    report["mode"] = "play"
    let asset = AVURLAsset(url: URL(fileURLWithPath: path))
    guard let vtrack = try? await asset.loadTracks(withMediaType: .video).first,
          let frames = try? await scanFrames(vtrack), frames.count > 100 else { fail(report, out, "读不出帧表") }
    report["source_frames"] = frameStats(frames)
    let cuts = threeCutPlan(frames)
    report["cuts"] = cutsJSON(cuts, frames)
    guard let comp = try? await buildComposition(asset, cuts) else { fail(report, out, "建合成失败") }
    let endTicks = Int64(seconds * Double(TS))
    let expected = expectedCompFrames(frames, cuts).filter { $0 < endTicks - 9000 }   // 最后 0.1 秒不算，避开收尾
    let cutTimes = cuts.dropFirst().map { $0.compStart }

    let item = AVPlayerItem(asset: comp)
    let output = AVPlayerItemVideoOutput(pixelBufferAttributes: rawPixelAttrs)
    item.add(output)
    let player = AVPlayer(playerItem: item)
    player.isMuted = true
    guard await waitReady(item) else { fail(report, out, "播放项没就绪") }
    _ = await seekAsync(player, .zero)

    var statusLog: [String] = []
    let tPlay = now()
    let obs = player.observe(\.timeControlStatus, options: [.new]) { p, _ in
        let s = ["paused", "waiting", "playing"][p.timeControlStatus.rawValue]
        statusLog.append("\(r3(now() - tPlay))s:\(s)")
    }
    let tap = FrameTap(output)
    tap.start()
    player.play()
    var tAtEnd = 0.0
    while now() - tPlay < seconds * 2 + 15 {
        if player.currentTime().seconds >= seconds { tAtEnd = now() - tPlay; break }
        try? await Task.sleep(nanoseconds: 2_000_000)
    }
    let got = tap.finish()
    player.pause()
    obs.invalidate()

    // ---- 分析 ----
    var seen = Set<Int64>()
    let uniq = got.filter { seen.insert($0.pts).inserted }
    let delivered = uniq.map { $0.pts }.sorted()
    let inRange = delivered.filter { $0 < endTicks - 9000 }
    // 配对口径：视频输出给的是「该显示的时刻」，会对齐到屏幕刷新，不一定等于帧的原始时间戳
    // （12-10 实测：25.3/41.3 毫秒那些帧差 8 毫秒左右）。帧与帧最近也隔 25.3 毫秒，所以按 ±12 毫秒配对仍是一对一。
    let miss = unmatched(expected, inRange, tol: 1080)
    let strictMiss = unmatched(expected, inRange)
    var offs: [Double] = []
    do {
        var j = 0
        for e in expected {
            while j < inRange.count && inRange[j] < e - 1080 { j += 1 }
            if j < inRange.count && abs(inRange[j] - e) <= 1080 { offs.append(1000 * secs(inRange[j] - e)); j += 1 }
        }
    }
    // 取到时刻比该帧的显示时刻晚了多少（毫秒）。播放器按时交帧时应在一个轮询周期内。
    let late = uniq.map { 1000 * secs($0.item - $0.pts) }
    // 相邻两帧：墙钟间隔减去应有的显示间隔。正值大就是卡了一下。
    var hiccups: [(at: Int64, ms: Double)] = []
    let byPts = uniq.sorted { $0.pts < $1.pts }
    for i in 1..<max(1, byPts.count) {
        let wall = 1000 * (byPts[i].host - byPts[i - 1].host)
        let should = 1000 * secs(byPts[i].pts - byPts[i - 1].pts)
        hiccups.append((byPts[i].pts, wall - should))
    }
    func window(_ c: Int64) -> [String: Any] {
        let lo = c - Int64(TS), hi = c + Int64(TS)
        let exp = expected.filter { $0 >= lo && $0 < hi }
        let del = inRange.filter { $0 >= lo && $0 < hi }
        let lateW = uniq.filter { $0.pts >= lo && $0.pts < hi }.map { 1000 * secs($0.item - $0.pts) }
        let hic = hiccups.filter { $0.at >= lo && $0.at < hi }.map { $0.ms }
        return ["cut_at_s": secs(c), "expected": exp.count, "delivered": del.count,
                "dropped": unmatched(exp, del, tol: 1080).count, "late_ms_max": lateW.max() ?? -1,
                "hiccup_ms_max": hic.max() ?? -1]
    }
    let access = item.accessLog()?.events.last
    report["play_seconds"] = seconds
    report["wall_s_to_reach_end"] = tAtEnd
    report["expected_frames"] = expected.count
    report["delivered_frames"] = inRange.count
    report["dropped_frames"] = miss.count
    report["unexpected_delivered"] = unmatched(inRange, expected, tol: 1080).count   // 配不上期望帧的（应为 0，否则是口径错）
    report["dropped_frames_strict_2ms"] = strictMiss.count
    report["display_offset_ms_abs_max"] = offs.map { abs($0) }.max() ?? -1
    report["display_offset_over_2ms"] = offs.filter { abs($0) > 2 }.count
    report["display_offset_values_ms"] = Array(Set(offs.map { r3($0) })).sorted().prefix(20).map { $0 }
    report["late_over_1_frame"] = late.filter { $0 > 34 }.count
    report["dropped_at_s"] = miss.prefix(40).map { secs($0) }
    report["late_ms_p50"] = percentile(late, 0.5)
    report["late_ms_p99"] = percentile(late, 0.99)
    report["late_ms_max"] = late.max() ?? -1
    report["hiccup_ms_max"] = hiccups.map { $0.ms }.max() ?? -1
    report["hiccups_over_20ms"] = hiccups.filter { $0.ms > 20 }.map { "\(r3(secs($0.at)))s:+\(r3($0.ms))ms" }
    report["cut_windows_1s"] = cutTimes.map(window)
    report["time_control_log"] = statusLog
    report["accesslog_dropped_video_frames"] = access.map { $0.numberOfDroppedVideoFrames } ?? -1
    report["footprint_mb"] = footprintMB()
    finish(report, out)
}

func footprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
}
