// 旧作品导入：把旧版文档（opencut，schema 31）的主场景换成我们的命令。换不了的、只能近似的，记进损失清单。
//
// 单位换算，旧 → 新：
// - 时间：整数 tick，每秒 120000 → flick，乘 5880，没有误差。
// - 位置：像素，原点在画布中心 → 画布的千分比，500 是正中。x = 500 + 像素 / 画布宽 × 1000，y 同理。
// - 缩放：倍数，1 是等比放进画布（旧版的 containScale）→ 千分比，1000 也是等比放进画布。
//   不等比的取横竖平均，记一笔。
// - 旋转：度 → 0.1 度。不透明度：0–1 → 千分比。
// - 音量：dB → 千分比，1000 × 10^(dB/20)。超过 4000（约 +12 dB）的截到 4000，记一笔。
// - 字号：画布高的 1/90 → 按 1080 高算的像素，乘 12。
// - 关键帧：时间相对元素开头 → 素材时间，sourceIn + 相对时间 × 5880。
//   元素变过速时这条不成立：这种片段的关键帧不导，记一笔。
//   曲线、两头外推、音量在 dB 上插值这些见 LegacyKeyframes.swift。
// - 蒙版：中心、宽高是元素画面的比例 → 千分比。羽化是画布像素（旧版唯一自己算羽化的 split 蒙版拿它当渐变宽度的像素数，
//   masks/builtin/definitions/split.ts 第 272–288 行；其余交给 opencut-wasm 的 applyMaskFeather，源码不在仓库里）
//   → 除以片段画面在画布上的短边换成千分比，按静态缩放算，近似。
// - 模糊：强度 0–100，横竖分开算 σ → 千分之一短边，取几何平均（见 blur(_:_:picture:)）。
// - 叠放：旧版渲染时把 [overlay…, main] 倒过来从下往上画，main 在最下面、overlay[0] 在最上面
//   （services/renderer/scene-builder.ts 第 242–250 行，预览和导出同一个函数）。我们后面的轨道盖在前面的上面，
//   所以先放主轨，再倒着放 overlay，音频轨放最后。
import Foundation

struct LegacyMapper {
    let canvasWidth: Double
    let canvasHeight: Double
    let settings: [String: Any]
    /// mediaId → assetVersion id（文档的 assetBindings）。
    let bindings: [String: String]
    let source: (String) throws -> LegacySource?
    private(set) var sources: [String: LegacySource] = [:]
    private(set) var commands: [any EditCommand] = []
    private(set) var losses: [LegacyLoss] = []
    private var trackCount: [String: Int] = [:]

    init(settings: [String: Any], bindings: [String: String], source: @escaping (String) throws -> LegacySource?) {
        let size = settings["canvasSize"] as? [String: Any] ?? [:]
        canvasWidth = max(1, Self.num(size["width"], 1920))
        canvasHeight = max(1, Self.num(size["height"], 1080))
        self.settings = settings
        self.bindings = bindings
        self.source = source
    }

    mutating func lose(_ kind: LegacyLoss.Kind, _ element: String?, _ what: String, _ why: String) {
        losses.append(LegacyLoss(kind: kind, element: element, what: what, why: why))
    }

    mutating func map(_ payload: [String: Any]) throws {
        canvas()
        let scenes = payload["scenes"] as? [[String: Any]] ?? []
        let main = scenes.first { $0["isMain"] as? Bool == true } ?? scenes.first
        for scene in scenes where (scene["id"] as? String) != (main?["id"] as? String) {
            lose(.dropped, nil, "场景「\(scene["name"] as? String ?? "")」", "只导主场景")
        }
        guard let main else { return }
        if let marks = main["bookmarks"] as? [Any], !marks.isEmpty {
            lose(.dropped, nil, "书签 \(marks.count) 个", "新版没有书签")
        }
        let tracks = main["tracks"] as? [String: Any] ?? [:]
        if let track = tracks["main"] as? [String: Any] { try visualTrack(track) }
        for track in (tracks["overlay"] as? [[String: Any]] ?? []).reversed() {
            switch track["type"] as? String {
            case "video": try visualTrack(track)
            case "text": textTrack(track)
            default:
                for e in Self.elements(track) {
                    lose(.dropped, e["id"] as? String, Self.typeName(e["type"]), "新版还没有贴纸、图形和效果层")
                }
            }
        }
        for track in tracks["audio"] as? [[String: Any]] ?? [] { try audioTrack(track) }
    }

    // MARK: - 画布

    private mutating func canvas() {
        let fps = settings["fps"] as? [String: Any] ?? [:]
        let rate = Self.num(fps["numerator"], 30) / max(1, Self.num(fps["denominator"], 1))
        let (w, h) = (Int(canvasWidth.rounded()), Int(canvasHeight.rounded()))
        let canvas = Canvas.fixed(width: w, height: h, fps: rate)
        commands.append(SetCanvas(width: canvas.width, height: canvas.height, frameDuration: canvas.frameDuration))
        if canvas.width != w || canvas.height != h {
            lose(.approximated, nil, "画布 \(w)×\(h)", "新版画布宽高要是偶数、不超过 8192，改成了 \(canvas.width)×\(canvas.height)")
        }
        if abs(canvas.frameDuration.fps - rate) > 0.001 {
            lose(.approximated, nil, "帧率 \(Self.format(rate))", "对到标准帧率 \(Self.format(canvas.frameDuration.fps))")
        }
        let background = settings["background"] as? [String: Any] ?? [:]
        let color = (background["color"] as? String ?? "#000000").lowercased()
        if let type = background["type"] as? String, type != "color" {
            lose(.dropped, nil, ["blur": "画布模糊背景", "image": "画布背景图"][type] ?? "画布背景（\(type)）", "新版画布背景是黑的")
        } else if !["#000", "#000000", "#000000ff", "black"].contains(color) {
            lose(.approximated, nil, "画布背景色 \(color)", "新版画布背景是黑的")
        }
    }

    // MARK: - 轨道

    private mutating func visualTrack(_ track: [String: Any]) throws {
        let id = newTrack("v")
        let hidden = track["hidden"] as? Bool ?? false, muted = track["muted"] as? Bool ?? false
        for e in Self.elements(track) {
            let eid = e["id"] as? String ?? ""
            guard ["video", "image"].contains(e["type"] as? String ?? "") else {
                lose(.dropped, eid, Self.typeName(e["type"]), "新版还没有贴纸、图形和效果层")
                continue
            }
            guard let (asset, timing) = try placed(e, eid) else { continue }
            let p = e["params"] as? [String: Any] ?? [:]
            var clip = timing.clip(eid, asset: asset)
            clip.transform = transform(p, eid)
            let silent = muted || p["muted"] as? Bool == true || e["isSourceAudioEnabled"] as? Bool == false
            if let blend = p["blendMode"] as? String, blend != "normal" {
                lose(.dropped, eid, "混合模式「\(Self.blendNames[blend] ?? blend)」", "新版没有混合模式，按正常叠放")
            }
            let speed = retimed(e, eid)
            clip.keys = keys(e, eid, sourceIn: clip.sourceIn, length: clip.duration, retimed: speed,
                             hasAudio: sources[asset]!.media.hasAudio)
            if sources[asset]!.media.hasAudio { setVolume(&clip, p, eid, silent: silent) }
            if hidden || e["hidden"] as? Bool == true { hide(&clip) }
            let picture = shown(sources[asset]!.media, scale: clip.transform.scale)
            clip.mask = mask(e, eid, shortSide: min(picture.0, picture.1))
            clip.blur = blur(e, eid, picture: picture)
            commands.append(InsertClip(track: id, clip: clip))
        }
    }

    private mutating func textTrack(_ track: [String: Any]) {
        let id = newTrack("t")
        let hidden = track["hidden"] as? Bool ?? false
        for e in Self.elements(track) {
            let eid = e["id"] as? String ?? ""
            let p = e["params"] as? [String: Any] ?? [:]
            let text = p["content"] as? String ?? ""
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                lose(.dropped, eid, "空白文字", "没有内容")
                continue
            }
            guard let timing = Timing(e) else {
                lose(.dropped, eid, "文字", "长度为 0 或位置为负")
                continue
            }
            let size = min(1000, max(1, Int((Self.num(p["fontSize"], 5) * 12).rounded())))
            var clip = Clip(id: eid, asset: "", sourceIn: 0, sourceOut: timing.length, start: timing.start,
                            title: Title(text: text, size: size))
            clip.transform = transform(p, eid)
            clip.keys = keys(e, eid, sourceIn: 0, length: timing.length, retimed: false, hasAudio: false)
            clip.blur = blur(e, eid, picture: nil)
            if hidden || e["hidden"] as? Bool == true { hide(&clip) }
            textStyle(p, eid)
            commands.append(InsertClip(track: id, clip: clip))
        }
    }

    private mutating func audioTrack(_ track: [String: Any]) throws {
        let id = newTrack("a")
        let muted = track["muted"] as? Bool ?? false
        for e in Self.elements(track) {
            let eid = e["id"] as? String ?? ""
            if e["sourceType"] as? String == "library" {
                lose(.dropped, eid, "曲库音乐「\(e["name"] as? String ?? "")」", "旧版只记了网址，没有文件")
                continue
            }
            guard let (asset, timing) = try placed(e, eid) else { continue }
            let p = e["params"] as? [String: Any] ?? [:]
            var clip = timing.clip(eid, asset: asset)
            let speed = retimed(e, eid)
            clip.keys = keys(e, eid, sourceIn: clip.sourceIn, length: clip.duration, retimed: speed, hasAudio: true)
            setVolume(&clip, p, eid, silent: muted || p["muted"] as? Bool == true)
            // 从视频分离出来的声音引用的是视频素材：只要声音，画面不透明度 0，免得盖住下面的轨道。
            if sources[asset]!.media.width > 0 {
                clip.transform.opacity = 0
                clip.keys[.opacity] = []
            }
            commands.append(InsertClip(track: id, clip: clip))
        }
    }

    // MARK: - 元素

    struct Timing {
        var start: Ticks, sourceIn: Ticks, length: Ticks

        init?(_ e: [String: Any]) {
            (start, sourceIn, length) = (LegacyMapper.ticks(e["startTime"]), LegacyMapper.ticks(e["trimStart"]),
                                         LegacyMapper.ticks(e["duration"]))
            guard length > 0, start >= 0, sourceIn >= 0 else { return nil }
        }

        func clip(_ id: String, asset: String) -> Clip {
            Clip(id: id, asset: asset, sourceIn: sourceIn, sourceOut: sourceIn + length, start: start)
        }
    }

    /// 元素的素材和起止；找不到素材登记、长度不对的记一笔，返回 nil。出点超出素材时长不到一帧的（秒数换算的误差）
    /// 截到结尾；超出更多的也截，记一笔。
    private mutating func placed(_ e: [String: Any], _ id: String) throws -> (String, Timing)? {
        guard var timing = Timing(e) else {
            lose(.dropped, id, "片段", "长度为 0 或位置为负")
            return nil
        }
        guard let version = (e["mediaId"] as? String).flatMap({ bindings[$0] }),
              let s = try sources[version] ?? source(version) else {
            lose(.dropped, id, "片段「\(e["name"] as? String ?? "")」", "旧库里找不到它的素材登记")
            return nil
        }
        sources[version] = s
        let media = s.media
        if !media.still, timing.sourceIn + timing.length > media.duration {
            guard timing.sourceIn < media.duration else {
                lose(.dropped, id, "片段「\(e["name"] as? String ?? "")」", "入点在素材结尾之后")
                return nil
            }
            let over = timing.sourceIn + timing.length - media.duration
            if over > max(media.frameDuration, TimeBase.perSecond / 30) {
                lose(.approximated, id, "片段结尾", "比素材长 \(Self.format(Double(over) / Double(TimeBase.perSecond))) 秒，截到素材结尾")
            }
            timing.length = media.duration - timing.sourceIn
        }
        return (version, timing)
    }

    private mutating func hide(_ clip: inout Clip) {
        clip.transform.opacity = 0
        clip.keys[.opacity] = []
        lose(.approximated, clip.id, "隐藏的画面", "新版没有隐藏开关，改成完全透明")
    }

    private mutating func transform(_ p: [String: Any], _ id: String) -> Transform {
        var t = Transform()
        t.x = clamp(.x, 500 + Self.num(p["transform.positionX"], 0) / canvasWidth * 1000, id)
        t.y = clamp(.y, 500 + Self.num(p["transform.positionY"], 0) / canvasHeight * 1000, id)
        t.scale = scale(Self.num(p["transform.scaleX"], 1), Self.num(p["transform.scaleY"], 1), id)
        t.rotation = clamp(.rotation, Self.num(p["transform.rotate"], 0) * 10, id)
        t.opacity = clamp(.opacity, Self.num(p["opacity"], 1) * 1000, id)
        return t
    }

    private mutating func scale(_ sx: Double, _ sy: Double, _ id: String) -> Int {
        if sx < 0 || sy < 0 { lose(.dropped, id, "翻转", "新版还没有翻转") }
        if abs(abs(sx) - abs(sy)) > 1e-6 { lose(.approximated, id, "不等比缩放", "新版缩放只有一个值，取了横竖的平均") }
        return clamp(.scale, (abs(sx) + abs(sy)) / 2 * 1000, id)
    }

    /// 静音的（轨道、元素静音，或视频关了原声）音量 0，音量关键帧也去掉，不然关键帧会盖过静态值把声音放出来。
    private mutating func setVolume(_ clip: inout Clip, _ p: [String: Any], _ id: String, silent: Bool) {
        if silent {
            clip.volume = 0
            clip.keys[.volume] = []
        } else {
            clip.volume = clamp(.volume, Self.permille(dB: Self.num(p["volume"], 0)), id)
        }
    }

    /// 变过速的记一笔（片段按原速放）。返回是不是变过速。
    private mutating func retimed(_ e: [String: Any], _ id: String) -> Bool {
        let rate = Self.num((e["retime"] as? [String: Any])?["rate"], 1)
        guard abs(rate - 1) > 1e-6 else { return false }
        lose(.dropped, id, "变速 ×\(Self.format(rate))", "新版还没有变速，这一段按原速放，内容和原来不同")
        return true
    }

    private mutating func textStyle(_ p: [String: Any], _ id: String) {
        var items: [String] = []
        if let font = p["fontFamily"] as? String, !font.isEmpty { items.append("字体 \(font)") }
        if let color = (p["color"] as? String)?.lowercased(), !["#fff", "#ffffff", "#ffffffff", "white"].contains(color) {
            items.append("颜色 \(color)")
        }
        if p["background.enabled"] as? Bool == true { items.append("背景") }
        if (p["fontWeight"] as? String).map({ $0 != "normal" }) ?? false { items.append("粗体") }
        if (p["fontStyle"] as? String).map({ $0 != "normal" }) ?? false { items.append("斜体") }
        if (p["textDecoration"] as? String).map({ $0 != "none" }) ?? false { items.append("下划线") }
        if Self.num(p["letterSpacing"], 0) != 0 { items.append("字距") }
        if (p["textAlign"] as? String).map({ $0 != "center" }) ?? false { items.append("对齐") }
        guard !items.isEmpty else { return }
        lose(.approximated, id, "文字样式（\(items.joined(separator: "、"))）", "新版文字只有内容、字号和位置，样式按默认画")
    }

    // MARK: - 蒙版、效果

    /// 片段画面在画布上的宽高，像素：素材转正后等比放进画布，再乘缩放。
    private func shown(_ m: MediaInfo, scale: Int) -> (Double, Double) {
        let turned = m.rotation % 180 != 0
        let (w, h) = (Double(turned ? m.height : m.width), Double(turned ? m.width : m.height))
        guard w > 0, h > 0 else { return (canvasWidth, canvasHeight) }
        let k = min(canvasWidth / w, canvasHeight / h) * max(1, Double(scale)) / 1000
        return (max(1, w * k), max(1, h * k))
    }

    private mutating func mask(_ e: [String: Any], _ id: String, shortSide: Double) -> Mask? {
        guard let list = e["masks"] as? [[String: Any]], let first = list.first else { return nil }
        if list.count > 1 { lose(.dropped, id, "第 2 个以后的蒙版（\(list.count - 1) 个）", "新版一个片段只有一个蒙版") }
        let type = first["type"] as? String ?? ""
        guard type == "rectangle" || type == "ellipse" else {
            lose(.dropped, id, "\(Self.maskNames[type] ?? type)蒙版", "新版蒙版只有矩形和椭圆")
            return nil
        }
        // 宽高直接是元素画面的比例：旧版矩形、椭圆都用 getBoxLikeGeometry 算，不乘 params.scale
        // （masks/builtin/box-like.ts 第 150–164 行，definitions/ellipse.ts 第 43、62 行）。
        let p = first["params"] as? [String: Any] ?? [:]
        var rotation = Int((Self.num(p["rotation"], 0) * 10).rounded()) % 3600
        if rotation > 1800 { rotation -= 3600 } else if rotation < -1800 { rotation += 3600 }
        let feather = Self.num(p["feather"], 0)
        if feather > 0 { lose(.approximated, id, "蒙版羽化", "旧版按画布像素算，换算成片段画面短边的比例，缩放有动画时会有出入") }
        if Self.num(p["strokeWidth"], 0) > 0 { lose(.dropped, id, "蒙版描边", "新版蒙版没有描边") }
        func bound(_ v: Double, _ r: ClosedRange<Int>) -> Int { min(r.upperBound, max(r.lowerBound, Int(v.rounded()))) }
        return Mask(shape: type == "rectangle" ? .rect : .ellipse,
                    x: bound(500 + Self.num(p["centerX"], 0) * 1000, -1000...2000),
                    y: bound(500 + Self.num(p["centerY"], 0) * 1000, -1000...2000),
                    w: bound(Self.num(p["width"], 0.6) * 1000, 1...3000),
                    h: bound(Self.num(p["height"], 0.6) * 1000, 1...3000), rotation: rotation,
                    feather: bound(feather / shortSide * 1000, 0...500),
                    inverted: p["inverted"] as? Bool ?? false)
    }

    /// 旧版模糊横竖分开算：σx = 强度 / 5 × 画面宽 / 1920，σy = 强度 / 5 × 画面高 / 1080，宽高是元素在画布上的大小
    /// （effects/definitions/blur.ts 第 59、102–106 行）。新版只有一个强度（千分之一短边），取 σx、σy 的几何平均；
    /// 横竖差得多（非 16:9 的画面）记一笔。文字的画面大小是文字框，这里不知道，按 16:9 算，记一笔。
    private mutating func blur(_ e: [String: Any], _ id: String, picture: (Double, Double)?) -> Blur? {
        var blur: Blur?
        for fx in e["effects"] as? [[String: Any]] ?? [] where fx["enabled"] as? Bool ?? true {
            let type = fx["type"] as? String ?? ""
            guard type == "blur", blur == nil else {
                lose(.dropped, id, "效果「\(type)」", "新版还没有这个效果")
                continue
            }
            let intensity = Self.num((fx["params"] as? [String: Any])?["intensity"], 15)
            guard intensity > 0 else { continue }
            let (w, h) = picture ?? (1920, 1080)
            let (sx, sy) = (intensity / 5 * w / 1920, intensity / 5 * h / 1080)
            blur = Blur(amount: min(100, max(1, Int(((sx * sy).squareRoot() / min(w, h) * 1000).rounded()))))
            if picture == nil {
                lose(.approximated, id, "文字上的模糊", "旧版按文字框的大小算模糊，换算是近似的")
            } else if abs(sx - sy) > 0.05 * max(sx, sy) {
                lose(.approximated, id, "模糊", "旧版横竖按不同强度模糊，新版只有一个强度，取了中间值")
            }
        }
        return blur
    }

    // MARK: - 小工具

    private mutating func newTrack(_ prefix: String) -> String {
        trackCount[prefix, default: 0] += 1
        return "\(prefix)\(trackCount[prefix]!)"
    }

    /// 四舍五入、截进这一项的范围；截了的记一笔。
    mutating func clamp(_ property: ClipProperty, _ value: Double, _ id: String) -> Int {
        let r = property.range
        let v = value.isFinite ? Int(max(-1e9, min(1e9, value)).rounded()) : r.lowerBound
        guard !r.contains(v) else { return v }
        let bounded = min(r.upperBound, max(r.lowerBound, v))
        let why = property == .volume ? "新版音量最多放大到约 +12 dB，超出的按 +12 dB 算" : "超出新版能调的范围，调到了最接近的值"
        lose(.approximated, id, "\(Self.name(property))超出范围", why)
        return bounded
    }

    static func ticks(_ v: Any?) -> Ticks { Ticks(num(v, 0).rounded()) * 5880 }

    static func num(_ v: Any?, _ fallback: Double) -> Double { (v as? NSNumber)?.doubleValue ?? fallback }

    static func permille(dB: Double) -> Double { 1000 * pow(10, dB / 20) }

    static func format(_ v: Double) -> String {
        String(format: "%.3f", v).replacingOccurrences(of: "\\.?0+$", with: "", options: .regularExpression)
    }

    static func elements(_ track: [String: Any]) -> [[String: Any]] { track["elements"] as? [[String: Any]] ?? [] }

    static func property(_ path: String) -> ClipProperty? {
        ["transform.positionX": .x, "transform.positionY": .y, "transform.rotate": .rotation, "opacity": .opacity,
         "volume": .volume][path]
    }

    static func name(_ p: ClipProperty) -> String {
        switch p {
        case .x: return "横向位置"
        case .y: return "纵向位置"
        case .scale: return "缩放"
        case .rotation: return "旋转"
        case .opacity: return "不透明度"
        case .volume: return "音量"
        }
    }

    static func typeName(_ type: Any?) -> String {
        ["sticker": "贴纸", "graphic": "图形", "effect": "效果层"][type as? String ?? ""] ?? "元素（\(type ?? "未知")）"
    }

    static let blendNames = ["multiply": "正片叠底", "screen": "滤色", "overlay": "叠加", "darken": "变暗",
                             "lighten": "变亮", "difference": "差值", "add": "相加"]

    /// 时间线上的位置，给人看：「1:02.5」。
    static func clock(_ t: Ticks) -> String {
        let s = Double(t) / Double(TimeBase.perSecond)
        return "\(Int(s) / 60):" + String(format: "%04.1f", s.truncatingRemainder(dividingBy: 60))
    }

    static let maskNames = ["split": "分割", "cinematic-bars": "宽银幕", "heart": "心形", "diamond": "菱形",
                            "star": "星形", "text": "文字形", "freeform": "自由形状"]
}
