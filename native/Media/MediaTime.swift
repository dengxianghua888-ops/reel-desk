// 内核的时间单位（整数 flick，1/705,600,000 秒）和系统媒体框架的 CMTime 互换。
// 705,600,000 小于 Int32 上限，可以直接当 CMTime 的时间刻度，换过去不丢精度；换回来时按最近的 flick 取整。
import CoreMedia
import Kernel

public enum MediaTime {
    /// CMTime 用的时间刻度：一秒 705,600,000 个 flick。
    public static let timescale = CMTimeScale(TimeBase.perSecond)

    /// 内核的帧长 → CMTime，精确。先约到最简：画布验过约完的分母在 32 位以内，以前记下的没约分的也一样换。
    public static func cmTime(_ frame: FrameDuration) -> CMTime {
        let r = frame.reduced
        return CMTime(value: r.value, timescale: CMTimeScale(r.timescale))
    }

    /// flick → CMTime，精确。
    public static func cmTime(_ ticks: Ticks) -> CMTime {
        CMTime(value: ticks, timescale: timescale)
    }

    /// CMTime → flick，四舍五入到最近的 flick。无效或无穷的时间返回 nil。
    public static func ticks(_ time: CMTime) -> Ticks? {
        guard time.isNumeric else { return nil }
        if time.timescale == timescale { return time.value }
        let converted = CMTimeConvertScale(time, timescale: timescale, method: .roundHalfAwayFromZero)
        return converted.isNumeric ? converted.value : nil
    }

    /// [start, end) → CMTimeRange。
    public static func range(_ start: Ticks, _ end: Ticks) -> CMTimeRange {
        CMTimeRange(start: cmTime(start), end: cmTime(end))
    }

    /// 秒（只用于显示和日志）。
    public static func seconds(_ ticks: Ticks) -> Double {
        Double(ticks) / Double(TimeBase.perSecond)
    }
}
