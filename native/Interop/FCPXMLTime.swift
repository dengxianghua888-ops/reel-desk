// 公用一个分母，让 flick、帧格和锚点坐标换算都走整数，不累积舍入误差。
import Kernel

struct FCPXMLTime {
    private let denominator: Int128
    private let unitsPerTick: Int128
    private let unitsPerFrame: Int128

    init(frame: FrameDuration) {
        unitsPerTick = Int128(frame.timescale)
        unitsPerFrame = Int128(frame.value) * Int128(TimeBase.perSecond)
        denominator = Int128(TimeBase.perSecond) * unitsPerTick
    }

    func ticks(_ ticks: Ticks) -> Int128 { Int128(ticks) * unitsPerTick }
    func nearest(_ time: Int128) -> Int128 { roundDown(time + unitsPerFrame / 2) }
    func roundDown(_ time: Int128) -> Int128 { time / unitsPerFrame * unitsPerFrame }
    func roundUp(_ time: Int128) -> Int128 { roundDown(time + unitsPerFrame - 1) }

    func xml(_ time: Int128) throws -> String {
        var a = time, b = denominator
        while b != 0 { (a, b) = (b, a % b) }
        guard let numerator = Int64(exactly: time / a), let scale = Int32(exactly: denominator / a) else {
            throw KernelError.invalid("时间无法用 FCPXML 1.10 的分数表示")
        }
        return scale == 1 ? "\(numerator)s" : "\(numerator)/\(scale)s"
    }
}
