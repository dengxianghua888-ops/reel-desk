// 原生读片小实测：打开原片、读信息、出首帧、随机定位取帧。不转码，不整文件读取。
import AVFoundation
import CoreGraphics
import Darwin

func ms(_ t0: Double) -> Double { (CFAbsoluteTimeGetCurrent() - t0) * 1000 }
func footprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1048576 : -1
}

let path = CommandLine.arguments[1]
func stage(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }
var result: [String: Any] = ["file": (path as NSString).lastPathComponent]

Task.detached {
    let t0 = CFAbsoluteTimeGetCurrent()
    let asset = AVURLAsset(url: URL(fileURLWithPath: path))
    let duration = try await asset.load(.duration)
    let vtracks = try await asset.loadTracks(withMediaType: .video)
    let atracks = try await asset.loadTracks(withMediaType: .audio)
    let v = vtracks[0]
    let (size, nominal, minDur, formats) = try await v.load(.naturalSize, .nominalFrameRate, .minFrameDuration, .formatDescriptions)
    result["probe_ms"] = ms(t0)
    stage("probe \(ms(t0))")
    result["duration_s"] = duration.seconds
    result["size"] = "\(Int(size.width))x\(Int(size.height))"
    result["nominal_fps"] = nominal
    result["min_frame_duration_s"] = minDur.seconds
    result["audio_tracks"] = atracks.count
    if let f = formats.first {
        let sub = CMFormatDescriptionGetMediaSubType(f)
        let chars = [24, 16, 8, 0].map { Character(UnicodeScalar(UInt8((sub >> $0) & 0xff))) }
        result["codec"] = String(chars)
        if let ext = CMFormatDescriptionGetExtensions(f) as? [String: Any] {
            result["transfer"] = ext[kCVImageBufferTransferFunctionKey as String] as? String ?? "?"
            result["primaries"] = ext[kCVImageBufferColorPrimariesKey as String] as? String ?? "?"
        }
    }

    // 首帧（精确到帧）
    let gen = AVAssetImageGenerator(asset: asset)
    gen.requestedTimeToleranceBefore = .zero
    gen.requestedTimeToleranceAfter = .zero
    gen.appliesPreferredTrackTransform = true
    let t1 = CFAbsoluteTimeGetCurrent()
    gen.requestedTimeToleranceAfter = CMTime(seconds: 0.1, preferredTimescale: 600)
    _ = try await gen.image(at: .zero)
    gen.requestedTimeToleranceAfter = .zero
    result["first_frame_ms"] = ms(t1)
    stage("first frame \(ms(t1))")
    result["open_to_first_frame_ms"] = ms(t0)

    // 随机定位取帧：精确到帧（最坏情况要从上一个关键帧解到目标帧）
    var exact: [Double] = []
    srand48(7)
    for _ in 0..<12 {
        let t = CMTime(seconds: 0.5 + drand48() * (duration.seconds - 2), preferredTimescale: 90000)
        let s = CFAbsoluteTimeGetCurrent()
        _ = try await gen.image(at: t)
        exact.append(ms(s))
        stage("exact seek \(ms(s))")
    }
    exact.sort()
    result["seek_exact_ms_median"] = exact[exact.count / 2]
    result["seek_exact_ms_max"] = exact.last!

    // 随机定位取帧：允许落在最近的关键帧（拖动时的做法）
    let gen2 = AVAssetImageGenerator(asset: asset)
    gen2.requestedTimeToleranceBefore = CMTime(seconds: 1, preferredTimescale: 600)
    gen2.requestedTimeToleranceAfter = CMTime(seconds: 1, preferredTimescale: 600)
    gen2.maximumSize = CGSize(width: 1920, height: 1080)
    var near: [Double] = []
    for _ in 0..<12 {
        let t = CMTime(seconds: 0.5 + drand48() * (duration.seconds - 2), preferredTimescale: 90000)
        let s = CFAbsoluteTimeGetCurrent()
        _ = try await gen2.image(at: t)
        near.append(ms(s))
        stage("near seek \(ms(s))")
    }
    near.sort()
    result["seek_keyframe_ms_median"] = near[near.count / 2]
    result["seek_keyframe_ms_max"] = near.last!

    // 播放器就绪
    let t2 = CFAbsoluteTimeGetCurrent()
    let item = AVPlayerItem(asset: asset)
    let player = AVPlayer(playerItem: item)
    while item.status == .unknown { try await Task.sleep(nanoseconds: 1_000_000) }
    result["player_ready_ms"] = ms(t2)
    result["player_status"] = item.status == .readyToPlay ? "ready" : "failed"
    _ = player
    result["footprint_mb"] = footprintMB()

    let data = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys, .prettyPrinted])
    print(String(data: data, encoding: .utf8)!)
    exit(0)
}
RunLoop.main.run()
