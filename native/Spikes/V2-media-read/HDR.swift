// 量四：系统把这条片认成什么（格式描述的色彩键），预览里取一帧和 ffmpeg 参考帧比颜色。
import AVFoundation
import CoreMedia
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 格式描述扩展里和颜色、HDR 有关的键，原样列出。
func colorKeys(_ ext: [String: Any]) -> [String: Any] {
    var out: [String: Any] = [:]
    for (k, v) in ext {
        let lk = k.lowercased()
        guard lk.contains("color") || lk.contains("transfer") || lk.contains("matrix") || lk.contains("range")
            || lk.contains("bitsper") || lk.contains("mastering") || lk.contains("contentlight") || lk.contains("ambient")
            || lk.contains("gamma") || lk.contains("chroma") || lk.contains("dolby") || lk.contains("hdr") else { continue }
        if let d = v as? Data { out[k] = "<\(d.count) 字节>" } else { out[k] = "\(v)" }
    }
    return out
}

func attachmentKeys(_ pb: CVPixelBuffer) -> [String: Any] {
    guard let a = CVBufferCopyAttachments(pb, .shouldPropagate) as? [String: Any] else { return [:] }
    return colorKeys(a)
}

/// 预览管线（AVPlayer + AVPlayerItemVideoOutput）里取 pts 那一帧。
func grab(_ asset: AVAsset, pts: Int64, settings: [String: Any]) async -> CVPixelBuffer? {
    let item = AVPlayerItem(asset: asset)
    let output = AVPlayerItemVideoOutput(outputSettings: settings)
    item.add(output)
    let player = AVPlayer(playerItem: item)
    player.isMuted = true
    guard await waitReady(item) else { return nil }
    _ = await seekAsync(player, cm(pts))
    let t0 = now()
    while now() - t0 < 10 {
        var disp = CMTime.invalid
        if output.hasNewPixelBuffer(forItemTime: cm(pts)),
           let pb = output.copyPixelBuffer(forItemTime: cm(pts), itemTimeForDisplay: &disp) {
            if ticks(disp) == pts { return pb }
            say("取到的帧时间 \(disp.seconds) 不是 \(secs(pts))")
        }
        usleep(1000)
    }
    _ = player
    return nil
}

/// x420（10 位双平面）拆成 yuv420p10le 的三个平面。
func planesFromX420(_ pb: CVPixelBuffer) -> YUV {
    CVPixelBufferLockBaseAddress(pb, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
    var y = [UInt16](repeating: 0, count: w * h)
    var u = [UInt16](repeating: 0, count: w * h / 4)
    var v = u
    let yb = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!, ys = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
    let cb = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!, cs = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
    for r in 0..<h {
        let row = (yb + r * ys).assumingMemoryBound(to: UInt16.self)
        for c in 0..<w { y[r * w + c] = row[c] >> 6 }
    }
    for r in 0..<h / 2 {
        let row = (cb + r * cs).assumingMemoryBound(to: UInt16.self)
        for c in 0..<w / 2 { u[r * w / 2 + c] = row[2 * c] >> 6; v[r * w / 2 + c] = row[2 * c + 1] >> 6 }
    }
    return YUV(w: w, h: h, y: y, u: u, v: v)
}

/// RGhA（半精度 RGBA）转成交错的 Float RGB。
func rgbFromHalf(_ pb: CVPixelBuffer) -> [Float]? {
    guard CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_64RGBAHalf else { return nil }
    CVPixelBufferLockBaseAddress(pb, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
    let base = CVPixelBufferGetBaseAddress(pb)!, bpr = CVPixelBufferGetBytesPerRow(pb)
    var out = [Float](repeating: 0, count: w * h * 3)
    for r in 0..<h {
        let row = (base + r * bpr).assumingMemoryBound(to: Float16.self)
        for c in 0..<w {
            let i = (r * w + c) * 3
            out[i] = Float(row[4 * c]); out[i + 1] = Float(row[4 * c + 1]); out[i + 2] = Float(row[4 * c + 2])
        }
    }
    return out
}

func savePNG(_ pb: CVPixelBuffer, _ path: String) {
    CVPixelBufferLockBaseAddress(pb, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
    guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pb), width: w, height: h, bitsPerComponent: 8,
                              bytesPerRow: CVPixelBufferGetBytesPerRow(pb), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
          let img = ctx.makeImage(),
          let dst = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil)
    else { return }
    CGImageDestinationAddImage(dst, img, nil)
    CGImageDestinationFinalize(dst)
}

/// SDR 预览（8 位 BGRA）的平均 R、G、B，用来看同一帧在「认成 HDR」和「没认出」两种情况下显示得差多少。
func meanBGRA(_ pb: CVPixelBuffer) -> [Double] {
    CVPixelBufferLockBaseAddress(pb, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
    let base = CVPixelBufferGetBaseAddress(pb)!, bpr = CVPixelBufferGetBytesPerRow(pb)
    var s = [Double](repeating: 0, count: 3)
    for r in 0..<h {
        let row = (base + r * bpr).assumingMemoryBound(to: UInt8.self)
        for c in 0..<w { s[0] += Double(row[4 * c + 2]); s[1] += Double(row[4 * c + 1]); s[2] += Double(row[4 * c]) }
    }
    return s.map { $0 / Double(w * h) }
}

@discardableResult
func sh(_ exe: String, _ args: [String]) -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    try? p.run()
    p.waitUntilExit()
    return p.terminationStatus
}

func runHDR(path: String, at: Double, ffmpeg: String, work: String, tag: String, report: Report, out: String?) async {
    report["mode"] = "hdr"
    report["file"] = (path as NSString).lastPathComponent
    let asset = AVURLAsset(url: URL(fileURLWithPath: path))
    guard let vtrack = try? await asset.loadTracks(withMediaType: .video).first,
          let fds = try? await vtrack.load(.formatDescriptions), let fd = fds.first else { fail(report, out, "读不出格式描述") }
    // 1. 系统读到的格式描述
    let ext = (CMFormatDescriptionGetExtensions(fd) as? [String: Any]) ?? [:]
    report["codec"] = fourcc(CMFormatDescriptionGetMediaSubType(fd))
    report["format_color_keys"] = colorKeys(ext)
    report["fd_transfer_function"] = ext[kCMFormatDescriptionExtension_TransferFunction as String] as? String ?? "（没有这个键）"
    report["fd_color_primaries"] = ext[kCMFormatDescriptionExtension_ColorPrimaries as String] as? String ?? "（没有这个键）"
    report["fd_ycbcr_matrix"] = ext[kCMFormatDescriptionExtension_YCbCrMatrix as String] as? String ?? "（没有这个键）"
    let chars = (try? await vtrack.load(.mediaCharacteristics)) ?? []
    report["track_contains_hdr_video"] = chars.contains(.containsHDRVideo)
    report["media_characteristics"] = chars.map { $0.rawValue }
    report["player_eligible_for_hdr_playback"] = AVPlayer.eligibleForHDRPlayback

    // 2. 选一帧（非关键帧，考验解码而不是只解关键帧）
    guard let frames = try? await scanFrames(vtrack), !frames.isEmpty else { fail(report, out, "读不出帧表") }
    let target = Int64(at * Double(TS))
    var k = frames.firstIndex { $0.pts >= target } ?? frames.count / 2
    while frames[k].isSync { k += 1 }
    let pts = frames[k].pts
    report["frame_pts_s"] = secs(pts)

    // 3. 预览管线取三份：解码原样（x420）、换到 BT.2020 HLG 的 R'G'B'（半精度）、换到 SDR sRGB（看图用）
    let raw = await grab(asset, pts: pts, settings: rawPixelAttrs)
    let hlgSettings: [String: Any] = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_64RGBAHalf,
        AVVideoAllowWideColorKey: true,
        AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                                    AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_2100_HLG,
                                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020],
    ]
    let hlg = await grab(asset, pts: pts, settings: hlgSettings)
    let sdr = await grab(asset, pts: pts, settings: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                                    AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2],
    ])
    guard let raw, let hlg else { fail(report, out, "预览管线取不到第 \(secs(pts)) 秒那一帧") }
    report["decoded_buffer_color_attachments"] = attachmentKeys(raw)
    report["hlg_buffer_color_attachments"] = attachmentKeys(hlg)
    if let sdr {
        savePNG(sdr, "\(work)/\(tag)-preview-sdr.png")
        report["sdr_png"] = "\(tag)-preview-sdr.png"
        report["sdr_preview_mean_rgb_8bit"] = meanBGRA(sdr)
        report["sdr_buffer_color_attachments"] = attachmentKeys(sdr)
    }
    let apple = planesFromX420(raw)
    guard let appleRGB = rgbFromHalf(hlg) else { fail(report, out, "HLG 输出不是半精度 RGBA") }

    // 4. ffmpeg 参考：从这一帧前 0.2 秒起解 13 帧，按亮度平面挑出同一帧（两边对变帧时间戳的取整可能差一两帧）
    let ss = String(format: "%.6f", secs(pts) - 0.2)
    let yuvPath = "\(work)/\(tag)-ff.yuv", rgbPath = "\(work)/\(tag)-ff-gbrpf32.raw"
    sh(ffmpeg, ["-v", "error", "-y", "-ss", ss, "-i", path, "-an", "-fps_mode", "passthrough", "-frames:v", "13", "-f", "rawvideo", "-pix_fmt", "yuv420p10le", yuvPath])
    guard let ffFrames = readYUV10(yuvPath, w: apple.w, h: apple.h), !ffFrames.isEmpty else { fail(report, out, "ffmpeg 参考帧没出来") }
    let cand = ffFrames.map { psnr10(apple.y, $0.y) }
    let best = cand.indices.max { cand[$0] < cand[$1] }!
    let ref = ffFrames[best]
    report["ffmpeg_candidates_y_psnr_db"] = cand
    report["ffmpeg_frame_index_matched"] = best
    // 参考口径：按 BT.2020 非恒定亮度矩阵、有限范围，转成 BT.2020 原色 + HLG 的全范围 R'G'B'，不改传递函数。
    // 原片的原色和传递函数没标，这里明确告诉 zscale 按 BT.2020 / HLG 理解（即样片本来想表达的意思）。
    let vf = "select='eq(n\\,\(best))',zscale=min=2020_ncl:pin=2020:tin=arib-std-b67:rin=limited:p=2020:t=arib-std-b67:r=full:filter=bilinear,format=gbrpf32le"
    sh(ffmpeg, ["-v", "error", "-y", "-ss", ss, "-i", path, "-an", "-fps_mode", "passthrough", "-frames:v", "1", "-vf", vf, "-f", "rawvideo", rgbPath])
    report["yuv_psnr_db"] = ["y": psnr10(apple.y, ref.y), "cb": psnr10(apple.u, ref.u), "cr": psnr10(apple.v, ref.v)]
    report["yuv_identical_pct"] = identicalPct(apple, ref)
    guard let refRGB = readGBRPf32(rgbPath, w: apple.w, h: apple.h, index: 0) else { fail(report, out, "读不出 ffmpeg RGB 参考") }
    report["rgb_hlg2020_compare"] = compareHLG(appleRGB, refRGB)
    // 同时给出解码原样直接按 BT.2020 矩阵换算的结果，用来区分「系统换色」和「两边色度插值」各占多少
    report["rgb_hlg2020_selfconvert_vs_ffmpeg"] = compareHLG(rgbFromYUV2020(apple), refRGB)
    report["apple_hlg_vs_selfconvert"] = compareHLG(appleRGB, rgbFromYUV2020(apple))
    for f in [yuvPath, rgbPath] { try? FileManager.default.removeItem(atPath: f) }
    finish(report, out)
}
