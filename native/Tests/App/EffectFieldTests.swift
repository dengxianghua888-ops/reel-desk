// 属性栏的画面、音量：数字按十分之一显示、填回去按范围夹住；改一项落成哪条命令（静态值 set_transform、
// set_volume，有关键帧时在播放头那一刻 set_keyframe，原有的过渡方式不变）；播放头换成素材时间、有关键帧时的
// 值都是内核算的；播放头不在片段上时有关键帧的项不让改；没有声音的片段切片里记着没有声音。◆ 在播放头那一帧
// （画布的帧格从时间线 0 起往下取整，落在这一帧里的关键帧算这一帧的）打或删关键帧，右键改过渡方式；上一个、
// 下一个关键帧。
import Foundation
import Kernel
import Testing

private let second = TimeBase.perSecond
/// 测试里一帧 0.1 秒。
private let f = second / 10

/// 视频 v0（0–2 秒，素材 1–3 秒）；文字 txt（0–2 秒）。
private func doc() throws -> Document {
    var d = Document()
    let f = try sample("效果素材.mov", bytes: 128)
    _ = try ImportAsset(id: "a", identity: try FileIdentity.read(f.path), media: eightSeconds).apply(to: &d)
    _ = try InsertClip(track: "v1", clip: Clip(id: "v0", asset: "a", sourceIn: second, sourceOut: 3 * second, start: 0))
        .apply(to: &d)
    _ = try AddText(track: "t1", id: "txt", start: 0, end: 2 * second, title: Title(text: "标题", size: 80), x: 500, y: 500)
        .apply(to: &d)
    return d
}

private func resolve(_ i: TimelineIntent, _ d: Document) -> TimelineIntent.Resolution { i.resolve(in: d) }

private func set(_ clip: String, _ p: ClipProperty, _ v: Int, at: Ticks = 0) -> TimelineIntent {
    .setProperty(clip: clip, property: p, value: v, at: at)
}

private func run(_ r: TimelineIntent.Resolution, _ d: inout Document) throws -> any EditCommand {
    guard case .run(let c) = r else { throw KernelError.invalid("应当是一条命令：\(r)") }
    _ = try c.apply(to: &d)
    return c
}

private func dropped(_ r: TimelineIntent.Resolution) -> String? {
    if case .drop(let why) = r { return why }
    return nil
}

@Suite struct EffectFieldTests {
    @Test func numbersShowAsTenthsAndParseBackInRange() {
        #expect([505, 500, -15, -5, 0].map(EffectField.text) == ["50.5", "50", "-1.5", "-0.5", "0"])
        #expect(EffectField.parse("50.5", .x) == 505)
        #expect(EffectField.parse(" 25 % ", .x) == 250)
        #expect(EffectField.parse("12.34°", .rotation) == 123)
        #expect(EffectField.parse("999", .opacity) == 1000)
        #expect(EffectField.parse("-5", .scale) == 0)
        #expect(EffectField.parse("1e300", .x) == 3000)
        #expect(EffectField.parse("abc", .x) == nil)
        #expect(EffectField.parse("inf", .volume) == nil)
        for p in ClipProperty.allCases {
            #expect(p.range.contains(EffectField.sliderRange(p).lowerBound) && p.range.contains(EffectField.sliderRange(p).upperBound))
        }
    }

    @Test func staticValuesBecomeSetTransformOrSetVolume() throws {
        var d = try doc()
        let x = try #require(try run(resolve(set("v0", .x, 250), d), &d) as? SetTransform)
        #expect(x.x == 250 && x.y == nil && x.scale == nil && x.rotation == nil && x.opacity == nil)
        #expect(d.clip("v0")?.clip.transform.x == 250)
        let vol = try #require(try run(resolve(set("v0", .volume, 1500), d), &d) as? SetVolume)
        #expect(vol.volume == 1500 && d.clip("v0")?.clip.volume == 1500)
        // 文字的位置也走 set_transform
        let y = try #require(try run(resolve(set("txt", .y, 300), d), &d) as? SetTransform)
        #expect(y.y == 300 && y.x == nil && d.clip("txt")?.clip.transform.y == 300)
        // 超出范围夹住；和现在一样的不发
        _ = try run(resolve(set("v0", .scale, 99_999), d), &d)
        #expect(d.clip("v0")?.clip.transform.scale == 10_000)
        #expect(dropped(resolve(set("v0", .opacity, 5000), d)) == UIText.noChange)
        #expect(dropped(resolve(set("gone", .x, 1), d)) == UIText.clipGone)
    }

    @Test func keyedPropertiesSetTheKeyframeAtThePlayhead() throws {
        var d = try doc()
        _ = try SetKeyframe(clip: "v0", property: .opacity, t: second, v: 0, curve: .ease).apply(to: &d)
        _ = try SetKeyframe(clip: "v0", property: .opacity, t: 2 * second, v: 1000).apply(to: &d)
        var c = try #require(d.clip("v0")?.clip)
        // 播放头 0.5 秒 → 素材 1.5 秒，缓入缓出正好一半
        let mid = EffectField.read(c, .opacity, playhead: second / 2, frame: f)
        #expect(mid == .init(value: 500, keyed: true, editable: true, at: c.sourceTime(atTimeline: second / 2)))
        #expect(mid.value == Int(c.value(.opacity, at: mid.at).rounded()))
        // 没有关键帧的项照常改静态值
        #expect(EffectField.read(c, .x, playhead: second / 2, frame: f)
                == .init(value: 500, keyed: false, editable: true, at: 3 * second / 2))
        // 播放头在片段外：显示最近那一头的值，不让改；按住时播放头才离开的，松手也不发（没有关键帧的照发）
        let after = EffectField.read(c, .opacity, playhead: 5 * second, frame: f)
        #expect(after.keyed && !after.editable && after.value == 1000)
        #expect(EffectField.intent(c, .opacity, 300, playhead: 5 * second, frame: f) == nil)
        #expect(EffectField.intent(c, .opacity, 300, playhead: second / 2, frame: f)
                == set("v0", .opacity, 300, at: mid.at))
        #expect(EffectField.intent(c, .x, 300, playhead: 5 * second, frame: f) != nil)
        // 新加一帧（linear）；改已有的一帧，过渡方式不变
        let added = try #require(try run(resolve(set("v0", .opacity, 800, at: mid.at), d), &d) as? SetKeyframe)
        #expect(added.t == mid.at && added.v == 800 && added.curve == .linear)
        let kept = try #require(try run(resolve(set("v0", .opacity, 200, at: second), d), &d) as? SetKeyframe)
        #expect(kept.curve == .ease)
        c = try #require(d.clip("v0")?.clip)
        #expect(c.keys[.opacity].map(\.v) == [200, 800, 1000] && c.transform.opacity == 1000)
        #expect(dropped(resolve(set("v0", .opacity, 800, at: mid.at), d)) == UIText.noChange)
    }

    @Test func diamondTogglesTheKeyframeOnThisFrame() throws {
        var d = try doc()
        var c = try #require(d.clip("v0")?.clip)
        // 播放头 0.53 秒落在 0.5 秒那一帧（素材 1.5 秒）：没有关键帧就用现在的值打一个
        let add = try #require(EffectField.toggleKey(c, .x, playhead: 53 * second / 100, frame: f))
        #expect(add == .setKeyframe(clip: "v0", property: .x, at: 3 * second / 2, value: 500, curve: nil))
        let key = try #require(try run(resolve(add, d), &d) as? SetKeyframe)
        #expect(key.t == 3 * second / 2 && key.v == 500 && key.curve == .linear)
        c = try #require(d.clip("v0")?.clip)
        #expect(EffectField.read(c, .x, playhead: 52 * second / 100, frame: f).key == .linear)
        #expect(EffectField.toggleKey(c, .x, playhead: second / 2, frame: f)
                == .removeKeyframe(clip: "v0", property: .x, at: 3 * second / 2))
        // 落在这一帧里（不在帧起点上）的关键帧算这一帧的：改过渡方式改的是它；跳到它上面也认得；上一帧的不算
        _ = try SetKeyframe(clip: "v0", property: .y, t: 3 * second / 2 + 7 * f / 10, v: 700).apply(to: &d)
        _ = try SetKeyframe(clip: "v0", property: .scale, t: 3 * second / 2 - f / 3, v: 700).apply(to: &d)
        c = try #require(d.clip("v0")?.clip)
        let near = EffectField.read(c, .y, playhead: second / 2, frame: f)
        #expect(near.at == 3 * second / 2 + 7 * f / 10 && near.key == .linear && near.value == 700)
        #expect(EffectField.read(c, .y, playhead: second / 2 + 7 * f / 10, frame: f).key == .linear)
        #expect(EffectField.read(c, .scale, playhead: second / 2, frame: f).key == nil)
        // 片段（2 秒）在一帧（0.3 秒）中间结束：最后那一帧截到出点，出点后面裁掉的关键帧不算
        _ = try SetKeyframe(clip: "v0", property: .rotation, t: 3 * second + f / 2, v: 100).apply(to: &d)
        c = try #require(d.clip("v0")?.clip)
        #expect(EffectField.read(c, .rotation, playhead: 19 * f, frame: 3 * f).key == nil)
        let hold = try #require(EffectField.setCurve(c, .y, .hold, playhead: second / 2, frame: f))
        #expect(try run(resolve(hold, d), &d) is SetKeyframe && d.clip("v0")?.clip.keys[.y].first?.curve == .hold)
        // 片段外不能打；删已经不在的被丢掉
        #expect(EffectField.toggleKey(c, .x, playhead: 5 * second, frame: f) == nil)
        #expect(EffectField.setCurve(c, .opacity, .ease, playhead: second / 2, frame: f) == nil)
        #expect(dropped(resolve(.removeKeyframe(clip: "v0", property: .opacity, at: second), d)) == UIText.keyGone)
    }

    @Test func neighborsAndDiamondsUseKeysInsideTheClip() throws {
        var d = try doc()
        // 素材 0.5 秒、3 秒（入点前、出点上）的不算；其余换成时间线时间：0.2、0.5、1.6 秒
        for (p, t) in [(ClipProperty.opacity, 12), (.opacity, 26), (.x, 15), (.y, 5), (.y, 30)] {
            _ = try SetKeyframe(clip: "v0", property: p, t: Ticks(t) * f, v: 100).apply(to: &d)
        }
        let c = try #require(d.clip("v0")?.clip)
        #expect(EffectField.keyTimes(c, from: 0, to: .max, gap: 1) == [2 * f, 5 * f, 16 * f])
        // 小菱形只找看得见的一段；挨得不到 gap 的只留前一个
        #expect(EffectField.keyTimes(c, from: 3 * f, to: 16 * f, gap: 1) == [5 * f])
        #expect(EffectField.keyTimes(c, from: 0, to: .max, gap: 4 * f) == [2 * f, 16 * f])
        #expect(EffectField.neighbors(c, playhead: 5 * f, frame: f) == (2 * f, 16 * f))
        #expect(EffectField.neighbors(c, playhead: 0, frame: f) == (nil, 2 * f))
        #expect(EffectField.neighbors(c, playhead: 2 * second, frame: f) == (16 * f, nil))
        #expect(EffectField.neighbors(c, playhead: 5 * f + f / 2, frame: f) == (2 * f, 16 * f)) // 同一帧里
    }

    @Test func thisFrameFollowsTheCanvasGridNotTheSourceFrames() throws {
        // 24 帧的素材放进 60 帧的画布：界面的一帧是 1/60 秒；相邻两帧各认各的关键帧（按素材的 1/24 秒，这两帧
        // 会被认成同一帧）
        var d = Document()
        var media = eightSeconds
        media.frameDuration = second / 24
        let file = try sample("24帧素材.mov", bytes: 128)
        _ = try ImportAsset(id: "a", identity: try FileIdentity.read(file.path), media: media).apply(to: &d)
        _ = try InsertClip(track: "v1", clip: Clip(id: "v0", asset: "a", sourceIn: second, sourceOut: 3 * second, start: 0))
            .apply(to: &d)
        _ = try SetCanvas(width: 1920, height: 1080, frameDuration: FrameDuration(value: 1, timescale: 60)).apply(to: &d)
        let f60 = second / 60
        let item = try #require(TimelineSlice.placed(d, "v0")?.item)
        #expect(item.frame == f60 && TimelineSlice.make(d, range: 0..<second, columns: 10).frame == f60)
        for n: Ticks in [30, 31] {
            _ = try SetKeyframe(clip: "v0", property: .opacity, t: second + n * f60, v: Int(n) * 10).apply(to: &d)
        }
        var c = try #require(d.clip("v0")?.clip)
        let a = EffectField.read(c, .opacity, playhead: 30 * f60 + f60 / 2, frame: item.frame)
        let b = EffectField.read(c, .opacity, playhead: 31 * f60 + f60 / 2, frame: item.frame)
        #expect(a.key == .linear && a.at == second + 30 * f60 && a.value == 300)
        #expect(b.key == .linear && b.at == second + 31 * f60 && b.value == 310)
        // 帧格从时间线 0 起，不从片段起点起；截在片段里
        c.start = f60 / 3
        #expect(EffectField.frameSpan(c, playhead: f60 / 2, frame: f60) == f60 / 3..<f60)
        #expect(EffectField.frameSpan(c, playhead: f60 + f60 / 2, frame: f60) == f60..<(2 * f60))
        // Agent 给的帧长没约分也不溢出：约得开的放得进；约不开、分母超过 Int32 的内核拒掉（#195），画布不变
        _ = try SetCanvas(width: 1920, height: 1080, frameDuration: FrameDuration(value: 1_000_000_000_000, timescale: 30_000_000_000_000))
            .apply(to: &d)
        #expect(TimelineSlice.frame(of: d) == second / 30)
        let canvas = d.canvas
        #expect(throws: KernelError.self) {
            _ = try SetCanvas(width: 1920, height: 1080,
                              frameDuration: FrameDuration(value: 1_000_000_000_000, timescale: 30_000_000_000_001)).apply(to: &d)
        }
        #expect(d.canvas == canvas && TimelineSlice.frame(of: d) == second / 30)
    }

    @Test func sliceKnowsWhichClipsHaveSound() throws {
        let d = try doc()
        #expect(TimelineSlice.placed(d, "v0")?.item.hasAudio == true)
        #expect(TimelineSlice.placed(d, "txt")?.item.hasAudio == false)
    }
}
