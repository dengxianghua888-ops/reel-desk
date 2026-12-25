// 量三的第三种做法：不用播放器定位，自己管解码器顺着解（AVAssetReader 读合成）。
// 往前拖、距离不远：接着往下解，不重新定位；往回拖或跳远：从目标帧重开读取器（读取器自己从前一个关键帧解起）。
// 这是剪辑软件常见的拖动引擎做法，用来回答「播放器定位不够快时，换自己的拖动引擎够不够」。
import AVFoundation
import CoreMedia
import Foundation

final class ReaderScrubber {
    let comp: AVAsset
    let track: AVAssetTrack
    let compEnd: CMTime
    let frameAt: (Double) -> Int64
    var reader: AVAssetReader?
    var output: AVAssetReaderTrackOutput?
    var lastPTS: Int64 = -1                 // 读取器最后解出的一帧
    var shown: Int64 = -1                   // 当前屏上那一帧
    var restarts = 0, decoded = 0
    private let lock = NSLock()
    private var target: Double?
    private var stop = false
    var pictures: [Got] = []                // 每出一张新画面记一条（pts、出画时刻）

    init(comp: AVAsset, track: AVAssetTrack, end: CMTime, frameAt: @escaping (Double) -> Int64) {
        self.comp = comp; self.track = track; self.compEnd = end; self.frameAt = frameAt
    }

    func request(_ t: Double) { lock.lock(); target = t; lock.unlock() }
    func halt() { lock.lock(); stop = true; lock.unlock() }

    private func restart(at pts: Int64) {
        reader?.cancelReading()
        restarts += 1
        guard let r = try? AVAssetReader(asset: comp) else { return }
        let o = AVAssetReaderTrackOutput(track: track, outputSettings: rawPixelAttrs)
        o.alwaysCopiesSampleData = false
        r.add(o)
        r.timeRange = CMTimeRange(start: cm(pts), end: compEnd)
        r.startReading()
        reader = r; output = o; lastPTS = -1
    }

    /// 把屏上画面推进到 target 时刻应显示的那一帧。返回是否出了新画面。
    private func serve(_ t: Double) -> Bool {
        let want = frameAt(t)
        if want == shown { return false }
        if lastPTS < 0 || want < lastPTS || want - lastPTS > Int64(TS) / 2 { restart(at: want) }
        var best: Int64 = -1
        while lastPTS < want, let o = output, let sb = o.copyNextSampleBuffer() {
            guard CMSampleBufferGetImageBuffer(sb) != nil else { continue }
            lastPTS = ticks(CMSampleBufferGetPresentationTimeStamp(sb))
            decoded += 1
            if lastPTS <= want + 180 { best = lastPTS }
        }
        guard best >= 0 else { return false }
        shown = best
        return true
    }

    func start() {
        let th = Thread { [self] in
            var served: Double? = nil
            while true {
                lock.lock(); let s = stop, t = target; lock.unlock()
                if s { break }
                if let t, t != served {
                    served = t
                    if serve(t) {
                        let g = Got(pts: shown, host: CACurrentMediaTime(), item: frameAt(t))
                        lock.lock(); pictures.append(g); lock.unlock()
                    }
                } else { usleep(500) }
            }
            reader?.cancelReading()
        }
        th.qualityOfService = .userInteractive
        th.start()
    }

    func snapshot() -> [Got] { lock.lock(); defer { lock.unlock() }; return pictures }
}

/// 用读取器引擎跑一条拖动路径。目标由主队列每 1/60 秒更新一次，引擎线程有空就追最新目标。
func runReaderScrub(comp: AVAsset, path p: DragPath, seconds: Double, frameAt: @escaping (Double) -> Int64,
                    compEnd: CMTime) async -> [String: Any] {
    guard let track = try? await comp.loadTracks(withMediaType: .video).first else { return ["error": "合成没有视频轨"] }
    let eng = ReaderScrubber(comp: comp, track: track, end: compEnd, frameAt: frameAt)
    eng.request(p.pos(0))
    eng.start()
    let t0 = now()
    while eng.snapshot().isEmpty && now() - t0 < 5 { try? await Task.sleep(nanoseconds: 1_000_000) }  // 起始画面不算
    let tStart = CACurrentMediaTime()
    final class Box { var requests = 0; var last = 0.0 }
    let box = Box()
    box.last = p.pos(0)
    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
        DispatchQueue.main.async {
            let tm = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
            tm.schedule(deadline: .now(), repeating: .nanoseconds(16_666_667), leeway: .microseconds(500))
            tm.setEventHandler {
                let t = CACurrentMediaTime() - tStart
                if t >= seconds { tm.cancel(); c.resume(); return }
                box.last = p.pos(t)
                box.requests += 1
                eng.request(box.last)
            }
            tm.resume()
        }
    }
    let tRelease = CACurrentMediaTime()
    let finalFrame = frameAt(box.last)
    var settle = -1.0
    while CACurrentMediaTime() - tRelease < 3 {
        if eng.snapshot().last?.pts == finalFrame { settle = 1000 * (CACurrentMediaTime() - tRelease); break }
        try? await Task.sleep(nanoseconds: 1_000_000)
    }
    eng.halt()
    let got = eng.snapshot().filter { $0.host >= tStart && $0.host < tStart + seconds }
    var perSec = [Int](repeating: 0, count: Int(seconds.rounded()))
    for g in got { let b = Int(g.host - tStart); if b >= 0 && b < perSec.count { perSec[b] += 1 } }
    let exact = got.filter { $0.pts == $0.item }.count   // 出的正是请求那一刻该显示的帧
    return [
        "drag": p.name, "seek": "解码器顺解（AVAssetReader）", "requests": box.requests,
        "reader_restarts": eng.restarts, "frames_decoded": eng.decoded,
        "new_pictures": got.count, "new_pictures_per_s": Double(got.count) / seconds,
        "new_pictures_per_s_each": perSec, "new_pictures_per_s_min": perSec.min() ?? 0,
        "exact_frame_pictures_per_s": Double(exact) / seconds,
        "seeks_started": eng.restarts, "seeks_completed": eng.restarts,
        "settle_after_release_ms": settle,
    ]
}
