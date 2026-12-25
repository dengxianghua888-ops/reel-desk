// 画布：成片的宽高和帧率，是文档上的明确字段（`Document.canvas`）。
//
// 以前画布取时间线上所有素材的最大宽高和最高帧率，插进一条竖屏或 60 帧的片段就会改画布：别的片段的画面跟着变，
// M-5 的渲染缓存整条失效，导出帧率也变。定了画布以后，只有改画布的那条命令会改它，差异里记一笔
// （`Diff.canvas`），撤销就是对调。
//
// 什么时候定：画布还空着时，insert_clip 放进第一个带画面的片段（视频或静态图），就在同一个差异里定下来，一步撤销，
// 撤销后画布回到空。全新的工程取这条素材转正后的宽高；老工程（没有这个字段、时间线上已经有画面）取插入前
// `renderCanvas` 算出来的，以后就固定了。宽高等比缩到 8192 以内、取偶数，帧率就近对到标准帧率，静态图用 30。
// 定了以后插进竖屏、60 帧的片段，画布都不变；要改用 set_canvas。
//
// 老工程打开时不改文档（不变量第 4 条）：下一次插入之前，渲染用 `renderCanvas` 照以前的规则算，逐帧不变。
import Foundation

/// 一帧多长：value / timescale 秒，比如 1001/30000 是 29.97 帧每秒。
public struct FrameDuration: Codable, Equatable, Hashable, Sendable {
    public var value: Int64
    public var timescale: Int64

    public init(value: Int64, timescale: Int64) {
        self.value = value
        self.timescale = timescale
    }

    /// 从 flick 换过来，约到最简。
    public init(ticks: Ticks) {
        var a = ticks, b = TimeBase.perSecond
        while b != 0 { (a, b) = (b, a % b) }
        self.init(value: ticks / a, timescale: TimeBase.perSecond / a)
    }

    /// 约到最简。分子、分母不都是正数时原样返回（交给 `Canvas.validate` 报错）。画布的帧长约完以后分母一定在
    /// Int32 以内（`Canvas.validate` 验过）；以前的版本记下的可能没约分，换 CMTime 前先取它。
    public var reduced: FrameDuration {
        guard value > 0, timescale > 0 else { return self }
        var a = value, b = timescale
        while b != 0 { (a, b) = (b, a % b) }
        return FrameDuration(value: value / a, timescale: timescale / a)
    }

    /// 一帧多少 flick：帧长换成 flick 只有这一处，界面、媒体都调它。8 种标准帧率正好整除，别的四舍五入；
    /// 不是正数时是 0，大到放不下时是 `Ticks.max`。不会溢出。
    public var ticks: Ticks {
        guard value > 0, timescale > 0 else { return 0 }
        let (whole, rest) = value.quotientAndRemainder(dividingBy: timescale)
        let (head, wide) = whole.multipliedReportingOverflow(by: TimeBase.perSecond)
        // rest × perSecond + timescale / 2 可能超过 64 位，用 128 位算；商小于 perSecond + 1，放得下。
        let product = rest.multipliedFullWidth(by: TimeBase.perSecond)
        let (low, carry) = product.low.addingReportingOverflow(UInt64(timescale / 2))
        let tail = timescale.dividingFullWidth((product.high + (carry ? 1 : 0), low)).quotient
        let (sum, over) = head.addingReportingOverflow(tail)
        return wide || over ? .max : sum
    }
}

public struct Canvas: Codable, Equatable, Hashable, Sendable {
    /// 宽、高，像素，偶数，16…8192。
    public var width: Int
    public var height: Int
    public var frameDuration: FrameDuration

    public init(width: Int, height: Int, frameDuration: FrameDuration) {
        self.width = width
        self.height = height
        self.frameDuration = frameDuration
    }

    func validate() throws {
        guard (16...8192).contains(width), (16...8192).contains(height), width % 2 == 0, height % 2 == 0 else {
            throw KernelError.invalid("画布宽高要是 16…8192 之间的偶数，给的是 \(width)×\(height)")
        }
        let f = frameDuration
        let (most, overflow) = f.value.multipliedReportingOverflow(by: 240)  // 分子很大时 240 × 分子会溢出
        guard f.value > 0, f.timescale > 0, f.timescale >= f.value, overflow || f.timescale <= most else {
            throw KernelError.invalid("画布的帧长不合法：要在 1…240 帧每秒之间")
        }
        // 媒体线换成 CMTime，分母是 32 位。看约到最简以后的：以前的版本记进日志的可能没约分（比如
        // 1000000000000/30000000000000），重放差异时不经过 set_canvas 的约分，照样要能打开。
        guard f.reduced.timescale <= Int64(Int32.max) else {
            throw KernelError.invalid("画布的帧长分母太大：约到最简以后不能超过 \(Int32.max)")
        }
    }

    /// 定画布用：宽高等比缩到 8192 以内、取偶数（至少 16），帧率就近对到标准帧率。
    static func fixed(width: Int, height: Int, fps: Double) -> Canvas {
        let longest = max(width, height, 1)
        var (w, h) = (width, height)
        if longest > 8192 { (w, h) = (width * 8192 / longest, height * 8192 / longest) }
        return Canvas(width: max(16, w - w % 2), height: max(16, h - h % 2), frameDuration: .standard(nearFPS: fps))
    }
}

extension FrameDuration {
    /// 标准帧率：23.976、24、25、29.97、30、50、59.94、60。
    static let standards = [(1001, 24000), (1, 24), (1, 25), (1001, 30000), (1, 30), (1, 50), (1001, 60000), (1, 60)]
        .map { FrameDuration(value: Int64($0.0), timescale: Int64($0.1)) }

    var fps: Double { Double(timescale) / Double(value) }

    /// 标准帧率里离 `fps` 最近的；`fps` 不是正数时是 30。
    static func standard(nearFPS fps: Double) -> FrameDuration {
        guard fps > 0 else { return FrameDuration(value: 1, timescale: 30) }
        return standards.min { abs($0.fps - fps) < abs($1.fps - fps) }!
    }
}

/// 差异里的一次改画布。`old` 为空是从没定过画布到定下来。
public struct CanvasChange: Codable, Equatable, Sendable {
    public var old: Canvas?
    public var new: Canvas?

    public init(old: Canvas?, new: Canvas?) {
        self.old = old
        self.new = new
    }

    var inverted: CanvasChange { CanvasChange(old: new, new: old) }
}

extension Document {
    /// 渲染用的画布（媒体线合成、界面预览都用这一个，不各算一份）。定过画布就是它；没定过的照以前的规则：
    /// 时间线上用到的带画面素材转正后的最大宽、高，帧率取其中最高的（静态图不算），都没有帧率时 30。
    /// 时间线上没有带画面的片段时为 nil。只看用到的素材（素材数），不扫片段。
    public var renderCanvas: Canvas? {
        if let canvas { return canvas }
        var width = 0, height = 0
        var frame: Ticks = 0
        for (id, n) in uses where n > 0 {
            guard let m = assets[id]?.media, m.width > 0, m.height > 0 else { continue }
            let turned = m.rotation % 180 != 0
            width = max(width, turned ? m.height : m.width)
            height = max(height, turned ? m.width : m.height)
            if !m.still, m.frameDuration > 0 { frame = frame == 0 ? m.frameDuration : min(frame, m.frameDuration) }
        }
        guard width > 0, height > 0 else { return nil }
        return Canvas(width: width, height: height,
                      frameDuration: frame > 0 ? FrameDuration(ticks: frame) : FrameDuration(value: 1, timescale: 30))
    }

    /// 放上片段 `clip` 时要不要顺带定画布：画布空着、这是带画面的素材片段时返回要定的画布，否则 nil。
    func canvasOnInsert(_ clip: Clip) -> CanvasChange? {
        guard canvas == nil, clip.title == nil, let m = assets[clip.asset]?.media, m.width > 0, m.height > 0 else {
            return nil
        }
        if let old = renderCanvas {
            return CanvasChange(old: nil, new: .fixed(width: old.width, height: old.height, fps: old.frameDuration.fps))
        }
        let turned = m.rotation % 180 != 0
        let fps = m.still || m.frameDuration <= 0 ? 30 : Double(TimeBase.perSecond) / Double(m.frameDuration)
        return CanvasChange(old: nil, new: .fixed(width: turned ? m.height : m.width, height: turned ? m.width : m.height,
                                                  fps: fps))
    }

    /// 套用一次改画布：`old` 要和现状一致。
    mutating func changeCanvas(_ change: CanvasChange) throws {
        guard canvas == change.old else { throw KernelError.invalid("要改的画布和文档现状不一致") }
        try change.new?.validate()
        canvas = change.new
    }
}

// MARK: - 命令

/// 改画布：宽高、帧率。片段的位置、缩放是千分比，跟着走，不用改；渲染缓存整条失效（变更流报整条时间线）。
public struct SetCanvas: EditCommand {
    public static let name = "set_canvas"
    public static let action = "设置画布"
    public static let summary = "改成片的宽高（16…8192 的偶数）和帧率；片段的位置、缩放按比例跟着走，不用改"
    public static var paramsSchema: String {
        Schema.text(Schema.object([
            "width": Schema.integer("宽，像素，偶数", minimum: 16, maximum: 8192),
            "height": Schema.integer("高，像素，偶数", minimum: 16, maximum: 8192),
            "frameDuration": Schema.object([
                "value": Schema.integer("分子", minimum: 1),
                "timescale": Schema.integer("分母；约到最简以后不超过 2147483647", minimum: 1),
            ], description: "一帧多长，value/timescale 秒（1001/30000 是 29.97 帧每秒，1/25 是 25），记进日志前约到最简；"
                + "不给就不变"),
        ], required: ["width", "height"]))
    }

    public var width: Int
    public var height: Int
    public var frameDuration: FrameDuration?

    /// 帧长约到最简再存：记进日志的就是最简的（2/60 记成 1/30）。
    public init(width: Int, height: Int, frameDuration: FrameDuration? = nil) {
        self.width = width
        self.height = height
        self.frameDuration = frameDuration?.reduced
    }

    enum CodingKeys: String, CodingKey { case width, height, frameDuration }

    /// Agent 按参数 JSON 调时也先约到最简。
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(width: try c.decode(Int.self, forKey: .width), height: try c.decode(Int.self, forKey: .height),
                  frameDuration: try c.decodeIfPresent(FrameDuration.self, forKey: .frameDuration))
    }

    public func apply(to doc: inout Document) throws -> Diff {
        let frame = frameDuration?.reduced ?? doc.canvas?.frameDuration
            ?? .standard(nearFPS: doc.renderCanvas?.frameDuration.fps ?? 30)
        let new = Canvas(width: width, height: height, frameDuration: frame)
        guard new != doc.canvas else { throw KernelError.invalid("画布和原来一样，没有改动") }
        let diff = Diff(canvas: CanvasChange(old: doc.canvas, new: new))
        try doc.apply(diff)
        return diff
    }
}
