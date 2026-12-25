// V2 原片直读：公共部分。计时、结果输出、读盘计数、页缓存驻留、样片帧表、三刀合成。
import AVFoundation
import CoreMedia
import Darwin
import Foundation

// MARK: - 计时和输出

@inline(__always) func now() -> Double { CFAbsoluteTimeGetCurrent() }
@inline(__always) func msSince(_ t: Double) -> Double { (now() - t) * 1000 }
func r3(_ x: Double) -> Double { (x * 1000).rounded() / 1000 }

func say(_ s: String) {
    FileHandle.standardError.write((s + "\n").data(using: .utf8)!)
}

/// 结果字典，线程安全；最后整体写成 JSON。
final class Report {
    private var d: [String: Any] = [:]
    private let lock = NSLock()
    subscript(key: String) -> Any? {
        get { lock.lock(); defer { lock.unlock() }; return d[key] }
        set { lock.lock(); d[key] = newValue.map(jsonSafe); lock.unlock() }
    }
    func emit(to path: String?) {
        lock.lock(); let copy = d; lock.unlock()
        let data = try! JSONSerialization.data(withJSONObject: copy, options: [.sortedKeys, .prettyPrinted])
        if let path { FileManager.default.createFile(atPath: path, contents: data) }
        print(String(data: data, encoding: .utf8)!)
    }
}

/// JSON 不接受 inf / nan，换成字符串。
func jsonSafe(_ v: Any) -> Any {
    switch v {
    case let x as Double: return x.isFinite ? r3(x) : (x.isNaN ? "nan" : (x > 0 ? "inf" : "-inf"))
    case let x as Float: return jsonSafe(Double(x))
    case let a as [Any]: return a.map(jsonSafe)
    case let m as [String: Any]: return m.mapValues(jsonSafe)
    default: return v
    }
}

func finish(_ report: Report, _ out: String?) -> Never {
    report.emit(to: out)
    exit(0)
}

func fail(_ report: Report, _ out: String?, _ msg: String) -> Never {
    report["error"] = msg
    report.emit(to: out)
    exit(2)
}

// MARK: - 读盘计数

/// 本进程从磁盘实际读入的字节数（rusage_info_v4.ri_diskio_bytesread）和块输入次数。
func diskRead() -> (bytes: UInt64, inblock: Int) {
    var info = rusage_info_v4()
    _ = withUnsafeMutablePointer(to: &info) { p in
        p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
    }
    var ru = rusage()
    getrusage(RUSAGE_SELF, &ru)
    return (info.ri_diskio_bytesread, ru.ru_inblock)
}

/// 文件在统一缓冲区缓存里驻留了多少页（mincore，和 vmtouch 同法）。不论是哪个进程读进来的都算。
/// evict=true 时先用 msync(MS_INVALIDATE) 把这个文件的缓存页丢掉（只丢缓存，不改文件）。
func cacheResidency(_ path: String, evict: Bool = false) -> (resident: Int, total: Int, pageBytes: Int) {
    let fd = open(path, O_RDONLY)
    guard fd >= 0 else { return (-1, -1, 0) }
    defer { close(fd) }
    var st = stat()
    fstat(fd, &st)
    let size = Int(st.st_size)
    let page = Int(getpagesize())
    guard size > 0, let base = mmap(nil, size, PROT_READ, MAP_SHARED, fd, 0), base != MAP_FAILED else { return (-1, -1, page) }
    defer { munmap(base, size) }
    if evict { msync(base, size, MS_INVALIDATE) }
    let pages = (size + page - 1) / page
    var vec = [CChar](repeating: 0, count: pages)
    mincore(base, size, &vec)
    let resident = vec.reduce(0) { $0 + (($1 & 1) != 0 ? 1 : 0) }
    return (resident, pages, page)
}

// MARK: - 时间换算

let TS: Int32 = 90000
func ticks(_ t: CMTime) -> Int64 { CMTimeConvertScale(t, timescale: TS, method: .roundHalfAwayFromZero).value }
func cm(_ ticks: Int64) -> CMTime { CMTime(value: ticks, timescale: TS) }
func secs(_ ticks: Int64) -> Double { Double(ticks) / Double(TS) }

// MARK: - 帧表

struct Frame { let pts: Int64; let isSync: Bool }   // pts 是轨道时间（已套编辑表），单位 1/90000 秒

/// 用样本游标只读索引（不读码流）列出全部视频帧，按显示顺序排好。
func scanFrames(_ track: AVAssetTrack) async throws -> [Frame] {
    guard track.canProvideSampleCursors else { throw NSError(domain: "v2", code: 1, userInfo: [NSLocalizedDescriptionKey: "轨道不支持样本游标"]) }
    let segments = try await track.load(.segments)
    // 媒体时间到轨道时间：只处理非空、速率为 1 的段（本样片是一个 8 毫秒空段加一个整段）。
    let maps: [(src: CMTimeRange, dst: CMTime)] = segments.filter { !$0.isEmpty }.map { ($0.timeMapping.source, $0.timeMapping.target.start) }
    func toTrack(_ mediaPTS: CMTime) -> Int64? {
        for m in maps where m.src.containsTime(mediaPTS) {
            return ticks(CMTimeAdd(m.dst, CMTimeSubtract(mediaPTS, m.src.start)))
        }
        return nil
    }
    guard let cursor = track.makeSampleCursorAtFirstSampleInDecodeOrder() else { return [] }
    var out: [Frame] = []
    out.reserveCapacity(20000)
    repeat {
        if let p = toTrack(cursor.presentationTimeStamp) {
            out.append(Frame(pts: p, isSync: cursor.currentSampleSyncInfo.sampleIsFullSync.boolValue))
        }
    } while cursor.stepInDecodeOrder(byCount: 1) == 1
    out.sort { $0.pts < $1.pts }
    return out
}

func frameStats(_ frames: [Frame]) -> [String: Any] {
    var durs: [Int64] = []
    for i in 1..<frames.count { durs.append(frames[i].pts - frames[i - 1].pts) }
    var hist: [Int64: Int] = [:]
    for d in durs { hist[d, default: 0] += 1 }
    let top = hist.sorted { $0.value > $1.value }.prefix(6).map { "\(r3(1000 * secs($0.key)))ms×\($0.value)" }
    let syncs = frames.enumerated().filter { $0.element.isSync }.map { $0.offset }
    var gops: [Int] = []
    for i in 1..<syncs.count { gops.append(syncs[i] - syncs[i - 1]) }
    return [
        "frames": frames.count,
        "first_pts_s": secs(frames.first!.pts),
        "keyframes": syncs.count,
        "gop_frames_min": gops.min() ?? 0, "gop_frames_max": gops.max() ?? 0,
        "frame_dur_ms_min": 1000 * secs(durs.min() ?? 0), "frame_dur_ms_max": 1000 * secs(durs.max() ?? 0),
        "frame_dur_top": top,
    ]
}

// MARK: - 三刀合成

struct Cut {
    let srcStart: Int64, srcEnd: Int64, compStart: Int64   // 源片轨道时间 [srcStart, srcEnd) 放到合成时间 compStart
}

/// 在 around 秒附近，从关键帧往后数 offsetFrames 帧，取那一帧做切点（保证不在关键帧上）。
func midGopFrame(_ frames: [Frame], around: Double, offsetFrames: Int) -> Int {
    let target = Int64(around * Double(TS))
    var k = frames.lastIndex { $0.isSync && $0.pts <= target } ?? 0
    k += offsetFrames
    while frames[k].isSync { k += 1 }
    return k
}

/// 三段：源片 60 秒附近取 11 秒、300 秒附近取 9 秒、480 秒附近取 11 秒，首尾相接。
/// 两个刀口落在合成时间约 11 秒、20 秒，30 秒的播放覆盖两个刀口。
func threeCutPlan(_ frames: [Frame]) -> [Cut] {
    let plan: [(Double, Int, Double)] = [(60.3, 13, 11.0), (300.6, 17, 9.0), (480.2, 11, 11.0)]
    var cuts: [Cut] = []
    var comp: Int64 = 0
    for (around, off, len) in plan {
        let a = midGopFrame(frames, around: around, offsetFrames: off)
        let wantEnd = frames[a].pts + Int64(len * Double(TS))
        var b = frames.firstIndex { $0.pts >= wantEnd } ?? (frames.count - 1)
        while frames[b].isSync { b += 1 }          // 出点也不落在关键帧上
        cuts.append(Cut(srcStart: frames[a].pts, srcEnd: frames[b].pts, compStart: comp))
        comp += frames[b].pts - frames[a].pts
    }
    return cuts
}

func buildComposition(_ asset: AVAsset, _ cuts: [Cut]) async throws -> AVMutableComposition {
    let comp = AVMutableComposition()
    for c in cuts {
        let range = CMTimeRange(start: cm(c.srcStart), end: cm(c.srcEnd))
        try await comp.insertTimeRange(range, of: asset, at: cm(c.compStart))
    }
    return comp
}

/// 合成里应当显示的每一帧（合成时间，1/90000 秒）。切点都取在帧边界上，所以就是落在各段里的源帧平移过去。
func expectedCompFrames(_ frames: [Frame], _ cuts: [Cut]) -> [Int64] {
    var out: [Int64] = []
    for c in cuts {
        for f in frames where f.pts >= c.srcStart && f.pts < c.srcEnd {
            out.append(c.compStart + (f.pts - c.srcStart))
        }
    }
    return out.sorted()
}

func cutsJSON(_ cuts: [Cut], _ frames: [Frame]) -> [[String: Any]] {
    cuts.map { c in
        let gopStart = frames.last { $0.isSync && $0.pts <= c.srcStart }!.pts
        return ["src_in_s": secs(c.srcStart), "src_out_s": secs(c.srcEnd), "comp_at_s": secs(c.compStart),
                "in_after_keyframe_ms": 1000 * secs(c.srcStart - gopStart)]
    }
}

// MARK: - 播放器和取帧

/// 10 位 4:2:0 双平面，解码器原生格式，取帧不额外换色。
let rawPixelAttrs: [String: Any] = [
    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
    kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
]

func waitReady(_ item: AVPlayerItem, timeout: Double = 20) async -> Bool {
    let t = now()
    while item.status == .unknown && now() - t < timeout { try? await Task.sleep(nanoseconds: 500_000) }
    return item.status == .readyToPlay
}

func seekAsync(_ player: AVPlayer, _ t: CMTime, before: CMTime = .zero, after: CMTime = .zero) async -> Bool {
    await withCheckedContinuation { cont in
        player.seek(to: t, toleranceBefore: before, toleranceAfter: after) { cont.resume(returning: $0) }
    }
}

/// 轮询视频输出，直到拿到一帧或超时。返回（像素缓冲，这一帧的显示时间）。
/// at 为空时按播放器当前时刻取；暂停时要给定一个真有画面的时刻（片头空编辑里没有画面，取不到）。
func pollFrame(_ out: AVPlayerItemVideoOutput, at: CMTime? = nil, timeout: Double = 10) -> (CVPixelBuffer, CMTime)? {
    let t0 = now()
    while now() - t0 < timeout {
        let it = at ?? out.itemTime(forHostTime: CACurrentMediaTime())
        if out.hasNewPixelBuffer(forItemTime: it) {
            var disp = CMTime.invalid
            if let pb = out.copyPixelBuffer(forItemTime: it, itemTimeForDisplay: &disp) { return (pb, disp) }
        }
        usleep(200)
    }
    return nil
}

func percentile(_ xs: [Double], _ p: Double) -> Double {
    guard !xs.isEmpty else { return .nan }
    let s = xs.sorted()
    return s[min(s.count - 1, Int((Double(s.count - 1) * p).rounded()))]
}
