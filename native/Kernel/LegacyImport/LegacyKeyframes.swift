// 旧作品导入：关键帧。旧版每个属性一条通道 {keys: [{time, value, segmentToNext}], extrapolation?: {before, after}}
// （animation/types.ts）。time 是相对元素开头的 tick，value 是旧单位。换成新版的：t = sourceIn + time × 5880。
// - 两头外推：旧版通道可以设 linear，首个关键帧之前、末个之后沿第一段、最后一段的直线继续走
//   （animation/interpolation.ts 第 205–226、260–282 行）。新版两头只保持首尾的值，所以在片段头尾各补一个关键帧，值按外推算好。
// - 音量：旧版先在 dB 上插值再换成增益（timeline/audio-state.ts 第 60–74 行），新版在增益上直线插值。dB 差超过 3 的直线段，
//   在 dB 上等分补点，每小段差不到 3 dB，听起来和原来一样（误差不到 0.2 dB）。
// - 曲线：step → hold，linear → linear，bezier → ease（记一笔）。
import Foundation

extension LegacyMapper {
    /// 旧版的一个关键帧，时间、值都还是旧单位。
    struct OldKey {
        var time: Double
        var value: Double
        var curve: KeyframeCurve
    }

    /// 元素的全部关键帧。`length` 是片段长度（flick），外推补到片段结尾。
    mutating func keys(_ e: [String: Any], _ id: String, sourceIn: Ticks, length: Ticks, retimed: Bool,
                       hasAudio: Bool) -> KeyframeSet {
        guard let animations = e["animations"] as? [String: Any], !animations.isEmpty else { return KeyframeSet() }
        if retimed {
            lose(.dropped, id, "变速片段上的关键帧", "变速以后关键帧的时间对不上，没导")
            return KeyframeSet()
        }
        var set = KeyframeSet()
        var scales: [String: [String: Any]] = [:]
        let size = (canvasWidth, canvasHeight)
        for (path, data) in animations.sorted(by: { $0.key < $1.key }) {
            guard let channel = data as? [String: Any], channel["keys"] is [[String: Any]] else {
                lose(.dropped, id, "「\(path)」的关键帧", "这种关键帧新版读不了")
                continue
            }
            if path == "transform.scaleX" || path == "transform.scaleY" {
                scales[path] = channel
                continue
            }
            guard let property = Self.property(path) else {
                lose(.dropped, id, "「\(path)」的关键帧", "新版这一项不能做关键帧")
                continue
            }
            if property == .volume && !hasAudio { continue }
            set[property] = frames(channel, property, id, sourceIn: sourceIn, length: length) {
                Self.convert(property, $0, canvas: size)
            }
        }
        let sx = scales["transform.scaleX"]?["keys"] as? [[String: Any]] ?? []
        let sy = scales["transform.scaleY"]?["keys"] as? [[String: Any]] ?? []
        if !sx.isEmpty, sx.map({ Self.num($0["time"], 0) }) == sy.map({ Self.num($0["time"], 0) }) {
            if zip(sx, sy).contains(where: { abs(Self.num($0["value"], 1) - Self.num($1["value"], 1)) > 1e-6 }) {
                lose(.approximated, id, "不等比缩放的关键帧", "新版缩放只有一个值，取了横竖的平均")
            }
            // 旧版横竖各算各的（rendering/animation-values.ts），曲线或两头外推不同时中间的值不同，新版只能按横向的走。
            func curve(_ k: [String: Any]) -> String { k["segmentToNext"] as? String ?? k["interpolation"] as? String ?? "linear" }
            let ends = { (path: String) in NSDictionary(dictionary: scales[path]?["extrapolation"] as? [String: Any] ?? [:]) }
            if zip(sx, sy).contains(where: { curve($0) != curve($1) })
                || ends("transform.scaleX") != ends("transform.scaleY") {
                lose(.approximated, id, "横竖缩放关键帧的曲线不同", "新版缩放只有一条曲线，按横向的算")
            }
            let merged = zip(sx, sy).map { x, y -> [String: Any] in
                var k = x
                k["value"] = (Self.num(x["value"], 1) + Self.num(y["value"], 1)) / 2
                return k
            }
            let channel: [String: Any] = ["keys": merged, "extrapolation": scales["transform.scaleX"]?["extrapolation"] ?? [:]]
            set[.scale] = frames(channel, .scale, id, sourceIn: sourceIn, length: length) { $0 * 1000 }
        } else if !scales.isEmpty {
            lose(.dropped, id, "缩放的关键帧", "横竖的关键帧时间对不上，新版缩放只有一个值")
        }
        return set
    }

    private mutating func frames(_ channel: [String: Any], _ property: ClipProperty, _ id: String, sourceIn: Ticks,
                                 length: Ticks, _ value: (Double) -> Double) -> [Keyframe] {
        var byTime: [Double: OldKey] = [:]
        for k in channel["keys"] as? [[String: Any]] ?? [] {
            guard let v = (k["value"] as? NSNumber)?.doubleValue else { continue }
            let curve: KeyframeCurve
            switch k["segmentToNext"] as? String ?? k["interpolation"] as? String {
            case "step", "hold": curve = .hold
            case "bezier": curve = .ease
            default: curve = .linear
            }
            let time = Self.num(k["time"], 0)
            byTime[time] = OldKey(time: time, value: v, curve: curve)
        }
        var keys = byTime.values.sorted { $0.time < $1.time }
        if keys.dropLast().contains(where: { $0.curve == .ease }) {
            lose(.approximated, id, "\(Self.name(property))关键帧的贝塞尔曲线", "换成了缓入缓出")
        }
        let ends = channel["extrapolation"] as? [String: Any] ?? [:]
        let span = Double(length) / 5880
        if ends["before"] as? String == "linear", keys.count >= 2, keys[0].time > 0 {
            keys.insert(OldKey(time: 0, value: Self.along(keys[0], keys[1], at: 0), curve: .linear), at: 0)
        }
        if ends["after"] as? String == "linear", keys.count >= 2, keys[keys.count - 1].time < span {
            let (last, before) = (keys[keys.count - 1], keys[keys.count - 2])
            keys[keys.count - 1].curve = .linear
            keys.append(OldKey(time: span, value: Self.along(last, before, at: span), curve: .linear))
        }
        if property == .volume { keys = Self.dBSteps(keys) }
        var out: [Ticks: Keyframe] = [:]
        for k in keys {
            let t = sourceIn + Ticks((k.time * 5880).rounded())
            out[t] = Keyframe(t: t, v: clamp(property, value(k.value), id), curve: k.curve)
        }
        return out.keys.sorted().map { out[$0]! }
    }

    /// 过 a、b 两点的直线在 `time` 处的值（旧版外推的算法）。
    static func along(_ a: OldKey, _ b: OldKey, at time: Double) -> Double {
        let span = b.time - a.time
        return span == 0 ? a.value : a.value + (time - a.time) / span * (b.value - a.value)
    }

    /// 音量的直线段在 dB 上等分补点，每小段不超过 3 dB，一段最多 32 份。
    static func dBSteps(_ keys: [OldKey]) -> [OldKey] {
        var out: [OldKey] = []
        for (i, a) in keys.enumerated() {
            out.append(a)
            guard a.curve == .linear, i + 1 < keys.count else { continue }
            let b = keys[i + 1]
            let n = min(32, Int((abs(b.value - a.value) / 3).rounded(.up)))
            guard n > 1 else { continue }
            for k in 1..<n {
                let f = Double(k) / Double(n)
                out.append(OldKey(time: a.time + (b.time - a.time) * f, value: a.value + (b.value - a.value) * f,
                                  curve: .linear))
            }
        }
        return out
    }

    static func convert(_ property: ClipProperty, _ v: Double, canvas: (Double, Double)) -> Double {
        switch property {
        case .x: return 500 + v / canvas.0 * 1000
        case .y: return 500 + v / canvas.1 * 1000
        case .scale: return v * 1000
        case .rotation: return v * 10
        case .opacity: return v * 1000
        case .volume: return permille(dB: v)
        }
    }
}
