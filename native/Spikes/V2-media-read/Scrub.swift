// 量三：模拟拖播放头。5 秒、每秒 60 次定位请求，统计每秒真正出来的新画面数。
// 做法照苹果 QA1820 的「追帧」：上一个定位没完成时只记下最新目标，完成后立刻去最新目标；
// 不在定位进行中再发定位（那样会把正在解的帧作废，越拖越出不来画面）。
import AVFoundation
import CoreMedia
import Foundation

enum SeekKind: String { case exact = "精确到帧", keyframe = "落关键帧" }

struct DragPath {
    let name: String
    let pos: (Double) -> Double            // 拖动开始后 t 秒，播放头在合成时间多少秒
}

final class ScrubSession {
    let player: AVPlayer
    let kind: SeekKind
    let path: DragPath
    let frameAt: (Double) -> Int64        // 某个时刻应当显示的那一帧
    var issued = 0, started = 0, completed = 0, cancelled = 0
    var inFlight = false
    var pending: Double?
    var targets = Set<Int64>()             // 真正发出去的定位，各自应当显示的帧
    var lastTarget: Double = 0
    var timer: DispatchSourceTimer?
    let t0 = now()
    var done: (() -> Void)?

    init(player: AVPlayer, kind: SeekKind, path: DragPath, frameAt: @escaping (Double) -> Int64) {
        self.player = player; self.kind = kind; self.path = path; self.frameAt = frameAt
    }

    func go(_ target: Double) {
        inFlight = true
        started += 1
        targets.insert(frameAt(target))
        let tol: CMTime = kind == .exact ? .zero : .positiveInfinity
        player.seek(to: CMTime(seconds: target, preferredTimescale: TS), toleranceBefore: tol, toleranceAfter: tol) { ok in
            DispatchQueue.main.async { [self] in
                if ok { completed += 1 } else { cancelled += 1 }
                inFlight = false
                if let p = pending { pending = nil; go(p) }
            }
        }
    }

    /// 在主队列上每 1/60 秒发一次定位请求，持续 seconds 秒。
    func run(seconds: Double, then: @escaping () -> Void) {
        done = then
        let tm = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        tm.schedule(deadline: .now(), repeating: .nanoseconds(16_666_667), leeway: .microseconds(500))
        tm.setEventHandler { [self] in
            let t = now() - t0
            if t >= seconds { tm.cancel(); done?(); return }
            let target = path.pos(t)
            issued += 1
            lastTarget = target
            if inFlight { pending = target } else { go(target) }
        }
        timer = tm
        tm.resume()
    }
}

func runScrub(path: String, seconds: Double, report: Report, out: String?) async {
    report["mode"] = "scrub"
    let asset = AVURLAsset(url: URL(fileURLWithPath: path))
    guard let vtrack = try? await asset.loadTracks(withMediaType: .video).first,
          let frames = try? await scanFrames(vtrack), frames.count > 100 else { fail(report, out, "读不出帧表") }
    let cuts = threeCutPlan(frames)
    report["cuts"] = cutsJSON(cuts, frames)
    guard let comp = try? await buildComposition(asset, cuts) else { fail(report, out, "建合成失败") }
    let compFrames = expectedCompFrames(frames, cuts)
    let compLen = secs(cuts.last!.compStart + cuts.last!.srcEnd - cuts.last!.srcStart)
    func frameAt(_ t: Double) -> Int64 {
        let x = Int64((t * Double(TS)).rounded())
        var lo = 0, hi = compFrames.count - 1
        while lo < hi { let m = (lo + hi + 1) / 2; if compFrames[m] <= x { lo = m } else { hi = m - 1 } }
        return compFrames[lo]
    }
    let c1 = secs(cuts[1].compStart), c2 = secs(cuts[2].compStart)
    let paths = [
        // 约 2.4 倍速匀速往前拖，跨两个刀口。30 帧素材每秒经过约 72 帧，比 60 次请求还多，每次请求都该是新画面。
        DragPath(name: "匀速 2.4 倍（\(r3(c1 - 2))→\(r3(c2 + 1)) 秒）") { t in (c1 - 2) + (c2 + 1 - (c1 - 2)) * t / seconds },
        // 来回快拖：整条合成走一个来回，平均约 12 倍速。
        DragPath(name: "来回快拖（0.5↔\(r3(compLen - 0.5)) 秒）") { t in 0.5 + (compLen - 1) * (1 - cos(2 * .pi * t / seconds)) / 2 },
    ]
    var results: [[String: Any]] = []
    for p in paths {
        for kind in [SeekKind.exact, .keyframe] {
            let item = AVPlayerItem(asset: comp)
            let output = AVPlayerItemVideoOutput(pixelBufferAttributes: rawPixelAttrs)
            item.add(output)
            let player = AVPlayer(playerItem: item)
            player.isMuted = true
            guard await waitReady(item) else { fail(report, out, "播放项没就绪") }
            _ = await seekAsync(player, CMTime(seconds: p.pos(0), preferredTimescale: TS))
            _ = pollFrame(output, timeout: 3)          // 起始画面先出来，不算进拖动
            let tap = FrameTap(output)
            tap.start()
            let s = ScrubSession(player: player, kind: kind, path: p, frameAt: frameAt)
            let tStart = CACurrentMediaTime()
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async { s.run(seconds: seconds) { c.resume() } }
            }
            // 松手：最后一个目标的画面多久出来
            let finalFrame = frameAt(s.lastTarget)
            let tRelease = CACurrentMediaTime()
            // 精确模式等最后目标那一帧出来；关键帧模式等定位全部完成。
            var settle = -1.0
            while CACurrentMediaTime() - tRelease < 3 {
                let quiet = await MainActor.run { !s.inFlight && s.pending == nil }
                if quiet && (kind == .keyframe || tap.snapshot().last?.pts == finalFrame) {
                    settle = 1000 * (CACurrentMediaTime() - tRelease); break
                }
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
            let got = tap.finish().filter { $0.host >= tStart && $0.host < tStart + seconds }
            // 连续两次取到的帧不同才算新画面
            var fresh: [Got] = []
            for g in got where fresh.last?.pts != g.pts { fresh.append(g) }
            var perSec = [Int](repeating: 0, count: Int(seconds.rounded()))
            for g in fresh { let b = Int(g.host - tStart); if b >= 0 && b < perSec.count { perSec[b] += 1 } }
            // 视频输出给的显示时刻会对齐到屏幕刷新（最多差约 8 毫秒），所以 ±12 毫秒内算命中目标帧
            let tg = s.targets.sorted()
            let exactHits = fresh.filter { g in
                var lo = 0, hi = tg.count
                while lo < hi { let m = (lo + hi) / 2; if tg[m] < g.pts - 1080 { lo = m + 1 } else { hi = m } }
                return lo < tg.count && abs(tg[lo] - g.pts) <= 1080
            }.count
            results.append([
                "drag": p.name, "seek": kind.rawValue,
                "requests": s.issued, "seeks_started": s.started, "seeks_completed": s.completed, "seeks_cancelled": s.cancelled,
                "new_pictures": fresh.count, "new_pictures_per_s": Double(fresh.count) / seconds,
                "new_pictures_per_s_each": perSec, "new_pictures_per_s_min": perSec.min() ?? 0,
                "exact_frame_pictures_per_s": Double(exactHits) / seconds,
                "settle_after_release_ms": settle,
            ])
            say("scrub \(p.name) \(kind.rawValue): \(fresh.count) 新画面 / \(seconds)s，每秒 \(perSec)")
            player.pause()
        }
        let r = await runReaderScrub(comp: comp, path: p, seconds: seconds, frameAt: frameAt, compEnd: cm(compFrames.last! + 1))
        say("scrub \(p.name) 解码器顺解: \(r["new_pictures"] ?? "?") 新画面，每秒 \(r["new_pictures_per_s_each"] ?? "?")")
        results.append(r)
    }
    report["drag_seconds"] = seconds
    report["requests_per_s"] = 60
    report["runs"] = results
    finish(report, out)
}
