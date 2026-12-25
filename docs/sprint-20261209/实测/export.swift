// 原生导出小实测。
// 用法：export <源片> <输出目录> <模式>
//   cut-pass   三段剪切（切点不在关键帧上），不重编码，直接拷贝码流
//   full-pass  整条不重编码
//   h264-1080  整条重编码成 1080p H.264
//   hevc-1080  整条重编码成 1080p HEVC
import AVFoundation
import Darwin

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

let src = CommandLine.arguments[1]
let outDir = CommandLine.arguments[2]
let mode = CommandLine.arguments[3]
var peak = 0.0
let sampler = DispatchSource.makeTimerSource(queue: .global())
sampler.schedule(deadline: .now(), repeating: .milliseconds(200))
sampler.setEventHandler { peak = max(peak, footprintMB()) }
sampler.resume()

Task.detached {
    let asset = AVURLAsset(url: URL(fileURLWithPath: src))
    let duration = try await asset.load(.duration)
    let v = try await asset.loadTracks(withMediaType: .video)[0]
    let a = try await asset.loadTracks(withMediaType: .audio).first

    let t0 = CFAbsoluteTimeGetCurrent()
    let comp = AVMutableComposition()
    let cv = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)!
    let ca = a == nil ? nil : comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
    let total = duration.seconds
    // 三段：切点故意不落在关键帧上
    let ranges: [(Double, Double)] = mode == "cut-pass"
        ? [(0.37, total * 0.2), (total * 0.3 + 0.41, total * 0.667), (total * 0.75 + 0.23, total - 0.5)]
        : [(0, total)]
    var cursor = CMTime.zero
    for (s, e) in ranges {
        let r = CMTimeRange(start: CMTime(seconds: s, preferredTimescale: 90000), end: CMTime(seconds: e, preferredTimescale: 90000))
        try cv.insertTimeRange(r, of: v, at: cursor)
        if let a, let ca { try ca.insertTimeRange(r, of: a, at: cursor) }
        cursor = cursor + r.duration
    }
    let buildMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000

    let preset: String
    switch mode {
    case "h264-1080": preset = AVAssetExportPreset1920x1080
    case "hevc-1080": preset = AVAssetExportPresetHEVC1920x1080
    default: preset = AVAssetExportPresetPassthrough
    }
    let out = URL(fileURLWithPath: outDir).appendingPathComponent("out-\(mode).mov")
    try? FileManager.default.removeItem(at: out)
    guard let session = AVAssetExportSession(asset: comp, presetName: preset) else { print("no session"); exit(2) }
    session.outputURL = out
    session.outputFileType = .mov
    let t1 = CFAbsoluteTimeGetCurrent()
    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
        session.exportAsynchronously { c.resume() }
    }
    let exportS = CFAbsoluteTimeGetCurrent() - t1
    let ok = session.status == .completed
    let size = (try? FileManager.default.attributesOfItem(atPath: out.path)[.size] as? Int) ?? 0
    let result: [String: Any] = [
        "mode": mode, "ok": ok, "error": session.error?.localizedDescription ?? "",
        "source_s": total, "output_s": cursor.seconds,
        "build_composition_ms": buildMs, "export_s": exportS,
        "speed_x_realtime": cursor.seconds / exportS,
        "output_mb": Double(size) / 1048576, "peak_footprint_mb": peak,
    ]
    let data = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys, .prettyPrinted])
    print(String(data: data, encoding: .utf8)!)
    exit(0)
}
RunLoop.main.run()
