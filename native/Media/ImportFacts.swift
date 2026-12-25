// 导入：探测结果（MediaFacts）转成内核登记素材用的媒体属性（MediaInfo），和拼 import_asset 命令的便利函数。
// 内核只记录这里给的值，不碰媒体框架；重放工程不再探测。
import CoreVideo
import Foundation
import Kernel

extension MediaInfo {
    /// 探测结果 → 内核的媒体属性。
    /// - 宽高是编码尺寸（旋转前），旋转另记，和探测一致。
    /// - 一帧多长按标称帧率换成 flick 整数：23.976、29.97、59.94 这类按 1001 分母算（如 23.976 → 29_429_400），
    ///   整数帧率按整数算；变帧素材的标称帧率是平均值，照它四舍五入。没有画面时为 0。
    /// - 色彩标记换成短名（BT.709、HLG、PQ、BT.2020、P3、BT.2020-NCL……），不认识的照抄原值，没标的给空串。
    /// - 编码、位深跟画面走；纯音频素材的编码是音频的四字符码，位深 0。
    public init(_ facts: MediaFacts) {
        let v = facts.video
        self.init(duration: facts.duration, width: v?.width ?? 0, height: v?.height ?? 0,
                  frameDuration: v.map { Self.frameDuration(fps: $0.nominalFrameRate) } ?? 0,
                  variableFrameRate: v?.variableFrameRate ?? false,
                  codec: v?.codec ?? facts.audio?.codec ?? "", bitDepth: v?.bitDepth ?? 0,
                  transfer: Self.name(v?.transferFunction, Self.transfers),
                  primaries: Self.name(v?.colorPrimaries, Self.primaries),
                  matrix: Self.name(v?.matrix, Self.matrices),
                  rotation: v?.rotation ?? 0, hasAudio: facts.audio != nil)
    }

    /// 标称帧率 → 一帧多少 flick。帧率不是正数时为 0。
    static func frameDuration(fps: Double) -> Ticks {
        guard fps > 0, fps.isFinite else { return 0 }
        let ntsc = (fps * 1.001).rounded()   // 23.976 → 24，29.97 → 30
        let whole = fps.rounded()
        let rate = if whole >= 1, abs(fps - whole) < 0.005 { whole }
            else if ntsc >= 1, abs(fps - ntsc * 1000 / 1001) < 0.005 { ntsc * 1000 / 1001 }
            else { fps }
        return Ticks((Double(TimeBase.perSecond) / rate).rounded())
    }

    private static func name(_ raw: String?, _ table: [String: String]) -> String {
        guard let raw else { return "" }
        return table[raw] ?? raw
    }

    private static let transfers: [String: String] = [
        kCVImageBufferTransferFunction_ITU_R_709_2 as String: "BT.709",
        kCVImageBufferTransferFunction_ITU_R_2100_HLG as String: "HLG",
        kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String: "PQ",
        kCVImageBufferTransferFunction_ITU_R_2020 as String: "BT.2020",
        kCVImageBufferTransferFunction_sRGB as String: "sRGB",
        kCVImageBufferTransferFunction_Linear as String: "Linear",
        kCVImageBufferTransferFunction_SMPTE_240M_1995 as String: "SMPTE-240M",
        kCVImageBufferTransferFunction_SMPTE_ST_428_1 as String: "SMPTE-428",
    ]

    private static let primaries: [String: String] = [
        kCVImageBufferColorPrimaries_ITU_R_709_2 as String: "BT.709",
        kCVImageBufferColorPrimaries_ITU_R_2020 as String: "BT.2020",
        kCVImageBufferColorPrimaries_P3_D65 as String: "P3",
        kCVImageBufferColorPrimaries_DCI_P3 as String: "DCI-P3",
        kCVImageBufferColorPrimaries_EBU_3213 as String: "EBU-3213",
        kCVImageBufferColorPrimaries_SMPTE_C as String: "SMPTE-C",
    ]

    private static let matrices: [String: String] = [
        kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String: "BT.709",
        kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String: "BT.601",
        kCVImageBufferYCbCrMatrix_ITU_R_2020 as String: "BT.2020-NCL",
        kCVImageBufferYCbCrMatrix_SMPTE_240M_1995 as String: "SMPTE-240M",
    ]
}

extension MediaProbe {
    /// 登记一个素材的命令：内核读原片身份（大小、修改时间、开头中间结尾各 64 KB 的指纹、文件书签），这里探测媒体属性
    /// （.cube 是 LUT，见 `info`）。
    /// 原片只读，不整文件读。会碰原片所在的盘：外接盘可能要等唤醒、沙盒里可能弹授权提示，
    /// 调用方放在自己的队列或任务上，别在主线程等。不是媒体文件时抛 MediaError。
    public static func importAsset(id: String, path: String) async throws -> ImportAsset {
        let media = try await info(URL(fileURLWithPath: path))
        let identity = try await withCheckedThrowingContinuation { (c: CheckedContinuation<FileIdentity, Error>) in
            // 读身份是同步的文件调用，授权提示没人答时会一直卡着：放在自己的串行队列上，不占并发线程池。
            identityQueue.async { c.resume(with: Result { try FileIdentity.read(path) }) }
        }
        return ImportAsset(id: id, identity: identity, media: media)
    }

    /// 碰原片所在盘的同步调用（读身份、核对素材）都放这个串行队列上，授权提示卡住时不占并发线程池。
    static let identityQueue = DispatchQueue(label: "media.import.identity", qos: .userInitiated)
}
