// 量一、量五：拿到路径到预览出第一帧；打开前后进程读了多少字节、文件进了多少缓存。
import AVFoundation
import CoreMedia
import Foundation

/// 每次在新进程里跑一遍。evict=true 先把样片从页缓存里丢掉，量冷读。
func runOpen(path: String, evict: Bool, report: Report, out: String?) async {
    let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? -1
    report["mode"] = "open"
    report["file_bytes"] = size
    report["evict"] = evict

    // 打开前：缓存驻留（可选先清掉）、本进程读盘计数
    let before = cacheResidency(path, evict: evict)
    let io0 = diskRead()
    report["cache_resident_before_pct"] = 100 * Double(before.resident) / Double(max(before.total, 1))

    // ---- 计时开始：手上只有一个路径 ----
    let t0 = now()
    let asset = AVURLAsset(url: URL(fileURLWithPath: path))
    let item = AVPlayerItem(asset: asset)
    let output = AVPlayerItemVideoOutput(pixelBufferAttributes: rawPixelAttrs)
    item.add(output)
    let player = AVPlayer(playerItem: item)
    player.isMuted = true
    guard await waitReady(item) else { fail(report, out, "播放项没就绪: \(String(describing: item.error))") }
    let tReady = msSince(t0)
    // 片头有 8 毫秒空编辑，0 秒整没有画面（精确定位到 0 会一直不返回）。
    // 从轨道的编辑段表读出第一段有画面的起点（只读索引），精确定位过去。
    guard let vtrack = try? await asset.loadTracks(withMediaType: .video).first,
          let segs = try? await vtrack.load(.segments),
          let firstSeg = segs.first(where: { !$0.isEmpty }) else { fail(report, out, "读不出编辑段表") }
    let firstPTS = firstSeg.timeMapping.target.start
    let tSegs = msSince(t0)
    _ = await seekAsync(player, firstPTS)
    let tSeek = msSince(t0)
    guard let (pb, disp) = pollFrame(output, at: firstPTS) else { fail(report, out, "10 秒内没拿到第一帧") }
    let tFirst = msSince(t0)
    // ---- 计时结束：第一帧已解码、在内存里可以画 ----
    let io1 = diskRead()
    let after = cacheResidency(path)

    report["open_to_ready_ms"] = tReady
    report["open_to_segments_ms"] = tSegs
    report["open_to_seeked_ms"] = tSeek
    report["open_to_first_frame_ms"] = tFirst
    report["first_frame_pts_s"] = disp.seconds
    report["first_frame_size"] = "\(CVPixelBufferGetWidth(pb))x\(CVPixelBufferGetHeight(pb))"
    report["first_frame_pixfmt"] = fourcc(CVPixelBufferGetPixelFormatType(pb))

    // 停两秒，看暂停状态下播放器会不会在后台接着读
    try? await Task.sleep(nanoseconds: 2_000_000_000)
    let io2 = diskRead()
    let idle = cacheResidency(path)

    let mb = { (b: UInt64) in Double(b) / 1_048_576 }
    report["disk_read_mb_to_first_frame"] = mb(io1.bytes - io0.bytes)
    report["disk_read_mb_plus_2s_idle"] = mb(io2.bytes - io0.bytes)
    report["inblock_ops_to_first_frame"] = io1.inblock - io0.inblock
    let pageMB = Double(after.pageBytes) / 1_048_576
    report["cache_new_mb_to_first_frame"] = Double(after.resident - before.resident) * pageMB
    report["cache_new_mb_plus_2s_idle"] = Double(idle.resident - before.resident) * pageMB
    report["cache_resident_after_pct"] = 100 * Double(idle.resident) / Double(max(idle.total, 1))
    report["read_share_of_file_pct"] = 100 * Double(io2.bytes - io0.bytes) / Double(max(size, 1))

    // 校准：自己用不走缓存的方式从片子中段读 32 MB，看计数器是否如数增加。证明计数器对这个文件有效。
    let fd = open(path, O_RDONLY)
    if fd >= 0 {
        _ = fcntl(fd, F_NOCACHE, 1)
        let chunk = 1 << 20
        let buf = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 16384)
        let io3 = diskRead()
        var got = 0
        let off = (size / 2) & ~(chunk - 1)
        for i in 0..<32 { got += max(0, pread(fd, buf, chunk, off_t(off + i * chunk))) }
        let io4 = diskRead()
        buf.deallocate(); close(fd)
        report["calibration_read_mb"] = Double(got) / 1_048_576
        report["calibration_counter_mb"] = mb(io4.bytes - io3.bytes)
    }
    _ = player
    finish(report, out)
}

func fourcc(_ v: OSType) -> String {
    let chars = [24, 16, 8, 0].map { Character(UnicodeScalar(UInt8((v >> UInt32($0)) & 0xff))) }
    return String(chars)
}
