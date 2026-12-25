// 探测出的素材属性。媒体线自己的结构，不依赖系统媒体框架的类型，可以直接存进内核或交给 Agent。
import Kernel

public struct MediaFacts: Codable, Equatable, Sendable {
    /// 容器时长，flick。
    public var duration: Ticks
    /// 文件大小，字节。
    public var fileSize: Int64
    /// 第一条视频轨；纯音频素材为 nil。
    public var video: Video?
    /// 第一条音频轨；没有声音为 nil。
    public var audio: Audio?

    public var hasVideo: Bool { video != nil }
    public var hasAudio: Bool { audio != nil }

    public init(duration: Ticks, fileSize: Int64, video: Video?, audio: Audio?) {
        self.duration = duration
        self.fileSize = fileSize
        self.video = video
        self.audio = audio
    }

    public struct Video: Codable, Equatable, Sendable {
        /// 编码尺寸（旋转前）。
        public var width: Int
        public var height: Int
        /// 顺时针旋转角度，0、90、180、270（来自轨道的 preferredTransform）。
        public var rotation: Int
        /// 名义帧率（容器给的平均值）。
        public var nominalFrameRate: Double
        /// 帧时长不一致（变帧）。
        public var variableFrameRate: Bool
        /// 编码四字码，如 `hvc1`、`avc1`、`apcn`。
        public var codec: String
        /// 每分量位深，如 8、10。
        public var bitDepth: Int
        /// CoreVideo 的色彩标记原值（`CVImageBufferTransferFunction` 等），没标就是 nil。
        public var transferFunction: String?
        public var colorPrimaries: String?
        public var matrix: String?

        public init(width: Int, height: Int, rotation: Int, nominalFrameRate: Double, variableFrameRate: Bool,
                    codec: String, bitDepth: Int, transferFunction: String?, colorPrimaries: String?, matrix: String?) {
            self.width = width
            self.height = height
            self.rotation = rotation
            self.nominalFrameRate = nominalFrameRate
            self.variableFrameRate = variableFrameRate
            self.codec = codec
            self.bitDepth = bitDepth
            self.transferFunction = transferFunction
            self.colorPrimaries = colorPrimaries
            self.matrix = matrix
        }

        /// 显示尺寸（转过 90、270 度时宽高互换）。
        public var displayWidth: Int { rotation % 180 == 0 ? width : height }
        public var displayHeight: Int { rotation % 180 == 0 ? height : width }

        /// 传递函数是 HLG 或 PQ。
        public var isHDR: Bool {
            transferFunction == "ITU_R_2100_HLG" || transferFunction == "SMPTE_ST_2084_PQ"
        }
    }

    public struct Audio: Codable, Equatable, Sendable {
        public var channels: Int
        public var sampleRate: Double
        /// 编码四字码，如 `aac `、`lpcm`。
        public var codec: String

        public init(channels: Int, sampleRate: Double, codec: String) {
            self.channels = channels
            self.sampleRate = sampleRate
            self.codec = codec
        }
    }
}
