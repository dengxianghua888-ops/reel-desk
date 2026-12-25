// 量四的比较：Y'CbCr 逐码值比；R'G'B'（BT.2020 原色、HLG）算 PSNR 和 ΔE_ITP（ITU-R BT.2124）。
import Foundation

struct YUV { let w: Int, h: Int; let y: [UInt16], u: [UInt16], v: [UInt16] }

/// 读 ffmpeg 输出的 yuv420p10le，多帧连着放。
func readYUV10(_ path: String, w: Int, h: Int) -> [YUV]? {
    guard let d = FileManager.default.contents(atPath: path) else { return nil }
    let frameBytes = w * h * 3 / 2 * 2
    var out: [YUV] = []
    d.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
        let all = raw.bindMemory(to: UInt16.self)
        var off = 0
        while (off + 1) * frameBytes <= d.count {
            let base = off * frameBytes / 2
            let y = Array(all[base..<base + w * h])
            let u = Array(all[base + w * h..<base + w * h * 5 / 4])
            let v = Array(all[base + w * h * 5 / 4..<base + w * h * 3 / 2])
            out.append(YUV(w: w, h: h, y: y, u: u, v: v))
            off += 1
        }
    }
    return out
}

/// 读 ffmpeg 输出的 gbrpf32le 第 index 帧，换成交错的 RGB。
func readGBRPf32(_ path: String, w: Int, h: Int, index: Int) -> [Float]? {
    guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
    defer { try? fh.close() }
    let n = w * h, frameBytes = n * 3 * 4
    try? fh.seek(toOffset: UInt64(index * frameBytes))
    guard let d = try? fh.read(upToCount: frameBytes), d.count == frameBytes else { return nil }
    var out = [Float](repeating: 0, count: n * 3)
    d.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
        let f = raw.bindMemory(to: Float.self)
        for i in 0..<n {
            out[3 * i] = f[2 * n + i]       // R 在第三个平面
            out[3 * i + 1] = f[i]           // G
            out[3 * i + 2] = f[n + i]       // B
        }
    }
    return out
}

func psnr10(_ a: [UInt16], _ b: [UInt16]) -> Double {
    var se = 0.0
    for i in 0..<min(a.count, b.count) { let d = Double(Int(a[i]) - Int(b[i])); se += d * d }
    let mse = se / Double(a.count)
    return mse == 0 ? .infinity : 10 * log10(1023 * 1023 / mse)
}

func identicalPct(_ a: YUV, _ b: YUV) -> Double {
    var same = 0
    for i in 0..<a.y.count where a.y[i] == b.y[i] { same += 1 }
    for i in 0..<a.u.count where a.u[i] == b.u[i] && a.v[i] == b.v[i] { same += 1 }
    return 100 * Double(same) / Double(a.y.count + a.u.count)
}

/// 自己按 BT.2020 非恒定亮度矩阵、有限范围把解码原样换成 R'G'B'。
/// 色度按 HEVC 默认的「左」位置做双线性插值（和参考那边的 zscale bilinear 同口径）。
func rgbFromYUV2020(_ f: YUV) -> [Float] {
    let w = f.w, h = f.h, cw = w / 2, ch = h / 2
    var out = [Float](repeating: 0, count: w * h * 3)
    func c(_ p: [UInt16], _ x: Int, _ y: Int) -> Float { Float(p[min(max(y, 0), ch - 1) * cw + min(max(x, 0), cw - 1)]) }
    for y in 0..<h {
        let cy = (Float(y) - 0.5) / 2, y0 = Int(floorf(cy)), fy = cy - Float(y0)
        for x in 0..<w {
            let x0 = x / 2, fx: Float = (x & 1) == 1 ? 0.5 : 0
            func bil(_ p: [UInt16]) -> Float {
                let a = c(p, x0, y0) * (1 - fx) + c(p, x0 + 1, y0) * fx
                let b = c(p, x0, y0 + 1) * (1 - fx) + c(p, x0 + 1, y0 + 1) * fx
                return a * (1 - fy) + b * fy
            }
            let Y = (Float(f.y[y * w + x]) - 64) / 876
            let Cb = (bil(f.u) - 512) / 896, Cr = (bil(f.v) - 512) / 896
            let i = (y * w + x) * 3
            out[i] = Y + 1.4746 * Cr
            out[i + 1] = Y - 0.16455 * Cb - 0.57135 * Cr
            out[i + 2] = Y + 1.8814 * Cb
        }
    }
    return out
}

// MARK: - ΔE_ITP

@inline(__always) func hlgInverseOETF(_ e: Float) -> Float {
    let a: Float = 0.17883277, b: Float = 0.28466892, c: Float = 0.55991073
    let x = max(e, 0)
    return x <= 0.5 ? x * x / 3 : (expf((x - c) / a) + b) / 12
}

@inline(__always) func pqInverseEOTF(_ y: Float) -> Float {
    let m1: Float = 0.1593017578125, m2: Float = 78.84375
    let c1: Float = 0.8359375, c2: Float = 18.8515625, c3: Float = 18.6875
    let ym = powf(max(y, 0), m1)
    return powf((c1 + c2 * ym) / (1 + c3 * ym), m2)
}

/// HLG 非线性 R'G'B' → ITP。按 BT.2100 参考显示：峰值 1000 cd/m²、系统伽马 1.2、黑电平 0。
@inline(__always) func itp(_ r: Float, _ g: Float, _ b: Float) -> SIMD3<Float> {
    let R = hlgInverseOETF(r), G = hlgInverseOETF(g), B = hlgInverseOETF(b)
    let ys = 0.2627 * R + 0.6780 * G + 0.0593 * B
    let k: Float = ys > 0 ? 1000 * powf(ys, 0.2) / 10000 : 0
    let Rd = k * R, Gd = k * G, Bd = k * B
    let L = pqInverseEOTF((1688 * Rd + 2146 * Gd + 262 * Bd) / 4096)
    let M = pqInverseEOTF((683 * Rd + 2951 * Gd + 462 * Bd) / 4096)
    let S = pqInverseEOTF((99 * Rd + 309 * Gd + 3688 * Bd) / 4096)
    let I = 0.5 * L + 0.5 * M
    let Ct = (6610 * L - 13613 * M + 7003 * S) / 4096
    let Cp = (17933 * L - 17390 * M - 543 * S) / 4096
    return SIMD3(I, 0.5 * Ct, Cp)
}

/// 两张 HLG R'G'B' 图的差：PSNR（R'G'B' 截到 0–1，峰值 1）、平均码值差（换算到 10 位）、ΔE_ITP 分布。
func compareHLG(_ a: [Float], _ b: [Float]) -> [String: Any] {
    let n = min(a.count, b.count) / 3
    var se = 0.0, absSum = 0.0, deSum = 0.0, deMax: Float = 0
    var over1 = 0, over5 = 0
    var hist = [Int](repeating: 0, count: 10001)       // 0.01 一格，到 100
    var meanA = SIMD3<Double>(0, 0, 0), meanB = SIMD3<Double>(0, 0, 0)
    for i in 0..<n {
        for ch in 0..<3 {
            let x = min(max(a[3 * i + ch], 0), 1), y = min(max(b[3 * i + ch], 0), 1)
            let d = Double(x - y)
            se += d * d; absSum += abs(d)
        }
        let p = itp(a[3 * i], a[3 * i + 1], a[3 * i + 2]), q = itp(b[3 * i], b[3 * i + 1], b[3 * i + 2])
        let dv = p - q
        let de = 720 * (dv * dv).sum().squareRoot()
        deSum += Double(de); deMax = max(deMax, de)
        if de > 1 { over1 += 1 }
        if de > 5 { over5 += 1 }
        hist[min(10000, Int(de * 100))] += 1
        meanA += SIMD3(Double(a[3 * i]), Double(a[3 * i + 1]), Double(a[3 * i + 2]))
        meanB += SIMD3(Double(b[3 * i]), Double(b[3 * i + 1]), Double(b[3 * i + 2]))
    }
    func pct(_ q: Double) -> Double {
        let want = Int(Double(n) * q)
        var acc = 0
        for (i, c) in hist.enumerated() { acc += c; if acc > want { return Double(i) / 100 } }
        return 100
    }
    let mse = se / Double(n * 3)
    meanA /= Double(n); meanB /= Double(n)
    return [
        "psnr_db": mse == 0 ? Double.infinity : 10 * log10(1 / mse),
        "mean_abs_diff_10bit_codes": 1023 * absSum / Double(n * 3),
        "delta_e_itp_mean": deSum / Double(n), "delta_e_itp_p50": pct(0.5), "delta_e_itp_p99": pct(0.99),
        "delta_e_itp_max": Double(deMax), "pct_pixels_de_over_1": 100 * Double(over1) / Double(n),
        "pct_pixels_de_over_5": 100 * Double(over5) / Double(n),
        "mean_rgb_a": [meanA.x, meanA.y, meanA.z], "mean_rgb_b": [meanB.x, meanB.y, meanB.z],
    ]
}
