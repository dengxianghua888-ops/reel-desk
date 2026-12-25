// V4 验证 · 合成描述（AVComposition + AVVideoComposition）和测量用的小工具。
import AVFoundation
import CoreGraphics
import Darwin
import ImageIO
import UniformTypeIdentifiers
import VideoToolbox

struct Spec {
    var src: URL
    var canvas = CGSize(width: 3840, height: 2160)
    var fps: Int32 = 30
    var mainStart = 60.0      // 主画面：原片第 60 秒起
    var overlayStart = 120.0  // 缩放叠加：同一条原片第 120 秒起（另一路解码）
    var duration = 30.0
    var fullBlur = false
    var plain = false         // 对照：不带合成描述，直接播原片
}

// 两条视频轨 + 一条自定义指令。剪切、换序只改这份描述，不搬媒体数据。
func buildComposition(_ spec: Spec) async throws -> (AVMutableComposition, AVMutableVideoComposition) {
    let asset = AVURLAsset(url: spec.src)
    guard let vt = try await asset.loadTracks(withMediaType: .video).first else {
        throw NSError(domain: "V4", code: 2, userInfo: [NSLocalizedDescriptionKey: "原片没有视频轨"])
    }
    let comp = AVMutableComposition()
    let dur = CMTime(seconds: spec.duration, preferredTimescale: 90000)
    func addTrack(from start: Double) throws -> AVMutableCompositionTrack {
        let t = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)!
        try t.insertTimeRange(CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 90000), duration: dur), of: vt, at: .zero)
        return t
    }
    let main = try addTrack(from: spec.mainStart)
    let overlay = try addTrack(from: spec.overlayStart)

    let vc = AVMutableVideoComposition()
    vc.customVideoCompositorClass = V4Compositor.self
    vc.frameDuration = CMTime(value: 1, timescale: spec.fps)
    vc.renderSize = spec.canvas
    vc.instructions = [V4Instruction(timeRange: CMTimeRange(start: .zero, duration: dur),
                                     mainID: main.trackID, overlayID: overlay.trackID, fullBlur: spec.fullBlur)]
    vc.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
    vc.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
    vc.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
    return (comp, vc)
}

// MARK: - 内存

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

// 每 20 毫秒采一次 phys_footprint，记峰值
final class MemSampler: @unchecked Sendable {
    private let lock = NSLock()
    private var running = true
    private var peakMB = 0.0
    private let done = DispatchSemaphore(value: 0)
    func start() {
        Thread.detachNewThread { [self] in
            while true {
                let v = footprintMB()
                lock.lock(); peakMB = max(peakMB, v); let go = running; lock.unlock()
                if !go { break }
                usleep(20_000)
            }
            done.signal()
        }
    }
    func stop() -> Double {
        lock.lock(); running = false; lock.unlock()
        done.wait()
        lock.lock(); defer { lock.unlock() }
        return peakMB
    }
}

// MARK: - 统计小工具

// 本进程累计 CPU 时间（用户 + 系统，秒）
func cpuSeconds() -> Double {
    var ru = rusage()
    getrusage(RUSAGE_SELF, &ru)
    return Double(ru.ru_utime.tv_sec + ru.ru_stime.tv_sec) + Double(ru.ru_utime.tv_usec + ru.ru_stime.tv_usec) / 1e6
}

func percentile(_ xs: [Double], _ p: Double) -> Double {
    guard !xs.isEmpty else { return .nan }
    let s = xs.sorted()
    return s[min(s.count - 1, Int((Double(s.count - 1) * p).rounded()))]
}

// JSON 不收 NaN / 无穷：没有样本的统计项记 -1
func r2(_ x: Double) -> Double { x.isFinite ? (x * 100).rounded() / 100 : -1 }

func log(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }

// MARK: - 帧比较：统一画进同一个 8 位 Rec.709 RGB 画布再逐像素比

struct Pixels { let w: Int; let h: Int; let bytes: [UInt8] }

func pixels(_ cg: CGImage, w: Int, h: Int) -> Pixels {
    var buf = [UInt8](repeating: 0, count: w * h * 4)
    buf.withUnsafeMutableBytes { p in
        let ctx = CGContext(data: p.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: V4Compositor.outSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.interpolationQuality = .none
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
    }
    return Pixels(w: w, h: h, bytes: buf)
}

func cgImage(_ pb: CVPixelBuffer) -> CGImage? {
    var img: CGImage?
    VTCreateCGImageFromCVPixelBuffer(pb, options: nil, imageOut: &img)
    return img
}

struct Diff { let psnr: Double; let lumaPsnr: Double; let meanAbs: Double; let maxAbs: Int; let over8Pct: Double }

// RGB 三通道：PSNR（相同为无穷，记作 99）、平均绝对差、最大差、差值 > 8 的通道占比；
// 另算亮度 PSNR（Rec.709 系数），把 4:2:0 / 4:2:2 色度下采样在纯色边缘造成的损失和其余损失分开看
func compare(_ a: Pixels, _ b: Pixels) -> Diff {
    precondition(a.w == b.w && a.h == b.h)
    var sse = 0.0, sad = 0.0, maxd = 0, over = 0, ysse = 0.0
    a.bytes.withUnsafeBufferPointer { pa in
        b.bytes.withUnsafeBufferPointer { pb in
            var i = 0
            let n = pa.count
            while i < n {
                for c in 0..<3 {
                    let d = abs(Int(pa[i + c]) - Int(pb[i + c]))
                    sse += Double(d * d); sad += Double(d)
                    if d > maxd { maxd = d }
                    if d > 8 { over += 1 }
                }
                let ya = 0.2126 * Double(pa[i]) + 0.7152 * Double(pa[i + 1]) + 0.0722 * Double(pa[i + 2])
                let yb = 0.2126 * Double(pb[i]) + 0.7152 * Double(pb[i + 1]) + 0.0722 * Double(pb[i + 2])
                ysse += (ya - yb) * (ya - yb)
                i += 4
            }
        }
    }
    let n = Double(a.w * a.h * 3)
    let mse = sse / n
    let psnr = mse == 0 ? 99 : 10 * log10(255 * 255 / mse)
    let ymse = ysse / Double(a.w * a.h)
    let ypsnr = ymse == 0 ? 99 : 10 * log10(255 * 255 / ymse)
    return Diff(psnr: r2(min(psnr, 99)), lumaPsnr: r2(min(ypsnr, 99)), meanAbs: (sad / n * 1000).rounded() / 1000, maxAbs: maxd, over8Pct: r2(Double(over) / n * 100))
}

func diffJSON(_ d: Diff) -> [String: Any] {
    ["psnr_db": d.psnr, "luma_psnr_db": d.lumaPsnr, "mean_abs": d.meanAbs, "max_abs": d.maxAbs, "pct_over_8": d.over8Pct]
}

func savePNG(_ cg: CGImage, _ url: URL) {
    guard let dst = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
    CGImageDestinationAddImage(dst, cg, nil)
    CGImageDestinationFinalize(dst)
}
