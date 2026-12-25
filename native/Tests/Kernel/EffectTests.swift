// 效果字段和第一批效果命令（K-13a）：插值只有 Clip.value 一处、按素材时间二分；剪、拖、分割不动关键帧；
// 每条命令一步撤销、重开和命令重放都一样、变更流只报这个片段；删最后一个关键帧画面不跳；静态图不受时长限制；
// 画布字段和老规则；clip-v4 带标题的工程升上来以后位置不变、日志行一个字节不改。
import Foundation
@testable import Kernel
import Testing

@Suite struct EffectTests {
    /// 插值：没有关键帧是静态值；两头按最近的关键帧取值；linear、hold、ease 各按前一个关键帧的 curve。
    @Test func valueInterpolatesBetweenKeyframes() {
        var c = clip("a", start: 10 * second, length: 4 * second, sourceIn: 2 * second)
        #expect(c.value(.opacity, at: 0) == 1000 && c.value(.volume, at: 0) == 1000)
        c.keys[.x] = [Keyframe(t: 0, v: 0, curve: .linear), Keyframe(t: 2 * second, v: 1000, curve: .hold),
                      Keyframe(t: 4 * second, v: 0, curve: .ease), Keyframe(t: 8 * second, v: 1000)]
        #expect(c.value(.x, at: -second) == 0 && c.value(.x, at: 9 * second) == 1000)  // 入出点外面也保留
        #expect(c.value(.x, at: second / 2) == 250 && c.value(.x, at: 2 * second) == 1000)
        #expect(c.value(.x, at: 3 * second) == 1000 && c.value(.x, at: 4 * second) == 0)  // hold 到下一个再跳
        #expect(c.value(.x, at: 5 * second) == 156.25)  // ease：u = 1/4 → 3u² − 2u³ = 0.15625
        // 时间线时间和素材时间：时间线 11 秒是素材 3 秒。
        #expect(c.sourceTime(atTimeline: 11 * second) == 3 * second && c.timelineTime(atSource: 3 * second) == 11 * second)
    }

    /// 分割、裁切、移动之后，同一个素材时间上的值不变，关键帧原样跟着两半走。
    @Test func editsKeepKeyframesOnSourceTime() throws {
        var doc = try withAsset()
        _ = try InsertClip(track: "v1", clip: clip("a", start: 0, length: 6 * second, sourceIn: second)).apply(to: &doc)
        _ = try SetKeyframe(clip: "a", property: .scale, t: second, v: 1000).apply(to: &doc)
        _ = try SetKeyframe(clip: "a", property: .scale, t: 7 * second, v: 2200, curve: .ease).apply(to: &doc)
        let keys = doc.clip("a")!.clip.keys
        let at = { (id: String, timeline: Ticks) in
            let c = doc.clip(id)!.clip
            return c.value(.scale, at: c.sourceTime(atTimeline: timeline))
        }
        let before = (at("a", 2 * second), at("a", 5 * second))
        _ = try SplitClip(clip: "a", at: 3 * second, newID: "b").apply(to: &doc)
        #expect(doc.clip("a")!.clip.keys == keys && doc.clip("b")!.clip.keys == keys)
        #expect((at("a", 2 * second), at("b", 5 * second)) == before)
        _ = try TrimClip(clip: "b", edge: .inPoint, by: second, ripple: false).apply(to: &doc)
        _ = try MoveClip(clip: "b", track: "v1", start: 20 * second).apply(to: &doc)
        #expect(doc.clip("b")!.clip.keys == keys && at("b", 21 * second) == before.1)
    }

    /// 每条命令一步撤销；重开（重放差异）和按命令重放结果一样；变更流只报这个片段的 [start, end)。
    @Test func effectCommandsAreOneStepEachAndSurviveReopen() async throws {
        let path = try scratchDirectory("effects") + "/p.sqlite"
        let engine = try Engine.open(path)
        _ = try await engine.perform(importAsset(), actor: "user")
        _ = try await engine.perform(InsertClip(track: "v1", clip: clip("a", start: second, length: 3 * second)), actor: "user")
        let plain = await engine.document()
        let changes = engine.changes()
        let commands: [any EditCommand] = [
            SetTransform(clip: "a", x: -1500, scale: 600, rotation: -450),
            SetVolume(clip: "a", volume: 2500),
            SetKeyframe(clip: "a", property: .opacity, t: 0, v: 0),
            SetKeyframe(clip: "a", property: .opacity, t: second, v: 1000, curve: .hold),
            RemoveKeyframe(clip: "a", property: .opacity, t: 0),
        ]
        var iterator = changes.makeAsyncIterator()
        for command in commands {
            let r = try await engine.perform(command, actor: "agent:t")
            let diff = try JSONDecoder().decode(Diff.self, from: Data(r.diff.utf8))
            #expect(diff.removed.map(\.clip.id) == ["a"] && diff.added.map(\.clip.id) == ["a"])
            #expect(await iterator.next()?.range == second..<(4 * second))
        }
        let edited = await engine.document()
        #expect(edited.clip("a")?.clip.transform == Transform(x: -1500, scale: 600, rotation: -450))
        await engine.close()
        let reopened = try Engine.open(path)
        #expect(await reopened.document() == edited)
        for _ in commands { _ = try await reopened.undo(actor: "user") }
        #expect(await reopened.document() == plain)
        await reopened.close()
        let (rebuilt, _) = try Engine.rebuild(path, mode: .command, useSnapshot: false)
        #expect(rebuilt == plain)
    }

    /// 删掉最后一个关键帧，它的值留作静态值：前后同一时刻的画面一样。有关键帧时改静态值报错。
    @Test func removingTheLastKeyframeKeepsItsValue() throws {
        var doc = try withAsset()
        _ = try InsertClip(track: "v1", clip: clip("a", start: 0, length: 4 * second)).apply(to: &doc)
        _ = try SetKeyframe(clip: "a", property: .y, t: 0, v: -800).apply(to: &doc)
        _ = try SetKeyframe(clip: "a", property: .y, t: second, v: 2700).apply(to: &doc)
        #expect(throws: KernelError.self) { _ = try SetTransform(clip: "a", y: 0).apply(to: &doc) }
        _ = try RemoveKeyframe(clip: "a", property: .y, t: 0).apply(to: &doc)
        #expect(doc.clip("a")!.clip.transform.y == 500)  // 还剩一个，静态值不动
        _ = try RemoveKeyframe(clip: "a", property: .y, t: second).apply(to: &doc)
        let c = doc.clip("a")!.clip
        #expect(c.keys.isEmpty && c.transform.y == 2700 && c.value(.y, at: 3 * second) == 2700)
    }

    /// 蒙版、模糊：参数里不写 rotation、feather、inverted 时解码补上，日志里写全；amount 0 去掉模糊；各一步，
    /// 差异只有这个片段；纯音频片段没有画面，不能加。
    @Test func maskAndBlurCommands() throws {
        var doc = try withAsset()
        _ = try InsertClip(track: "v1", clip: clip("a", start: 0, length: 2 * second)).apply(to: &doc)
        let registry = CommandRegistry.standard
        let mask = try registry.decode(name: "set_mask", params: Data(#"{"clip":"a","shape":"ellipse","x":500,"y":400,"w":300,"h":300}"#.utf8))
        #expect(try CanonicalJSON.string(mask)
            == #"{"clip":"a","feather":0,"h":300,"inverted":false,"rotation":0,"shape":"ellipse","w":300,"x":500,"y":400}"#)
        let blur = try registry.decode(name: "set_blur", params: Data(
            #"{"clip":"a","amount":30,"region":{"shape":"rect","x":200,"y":200,"w":100,"h":100}}"#.utf8))
        for command in [mask, blur, SetBlur(clip: "a", amount: 0), RemoveMask(clip: "a")] as [any EditCommand] {
            let before = doc
            let diff = try command.apply(to: &doc)
            #expect(diff.removed.map(\.clip.id) == ["a"] && diff.added.map(\.clip.id) == ["a"])
            var back = doc
            try diff.inverted().apply(to: &back)
            #expect(back == before)
            if command is SetBlur, doc.clip("a")!.clip.blur != nil {
                #expect(doc.clip("a")!.clip.blur == Blur(amount: 30, region: Mask(shape: .rect, x: 200, y: 200, w: 100, h: 100)))
                #expect(doc.clip("a")!.clip.mask == Mask(shape: .ellipse, x: 500, y: 400, w: 300, h: 300))
            }
        }
        #expect(doc.clip("a")!.clip.mask == nil && doc.clip("a")!.clip.blur == nil)
        var audio = importAsset("m")
        (audio.asset.media.width, audio.asset.media.height) = (0, 0)
        _ = try audio.apply(to: &doc)
        _ = try InsertClip(track: "a1", clip: clip("m", start: 0, length: second, asset: "m")).apply(to: &doc)
        #expect(throws: KernelError.self) { _ = try SetMask(clip: "m", mask: Mask(shape: .rect, x: 0, y: 0, w: 9, h: 9)).apply(to: &doc) }
        #expect(throws: KernelError.self) { _ = try SetBlur(clip: "m", amount: 10).apply(to: &doc) }
    }

    /// 蒙版、模糊的范围是公开的一份：放上时按它验，参数说明的上下限也取它；边界能放，出一格报错。
    @Test func maskAndBlurRangesAreTheOnesValidated() throws {
        var doc = try withAsset()
        _ = try InsertClip(track: "v1", clip: clip("a", start: 0, length: 2 * second)).apply(to: &doc)
        func bounds(_ schema: String, _ key: String) throws -> [Int]? {
            let root = try JSONSerialization.jsonObject(with: Data(schema.utf8)) as? [String: Any]
            let node = (root?["properties"] as? [String: Any])?[key] as? [String: Any]
            return [node?["minimum"], node?["maximum"]].map { $0 as? Int ?? .min }
        }
        let base = Mask(shape: .rect, x: 500, y: 500, w: 500, h: 500)
        for f in Mask.Field.allCases {
            let r = Mask.range(of: f)
            #expect(try bounds(SetMask.paramsSchema, f.rawValue) == [r.lowerBound, r.upperBound])
            for (v, ok) in [(r.lowerBound, true), (r.upperBound, true), (r.lowerBound - 1, false), (r.upperBound + 1, false)] {
                var m = base, d = doc
                m[f] = v
                #expect(m[f] == v)
                if ok {
                    _ = try SetMask(clip: "a", mask: m).apply(to: &d)
                } else {
                    #expect(throws: KernelError.self) { _ = try SetMask(clip: "a", mask: m).apply(to: &d) }
                    #expect(throws: KernelError.self) { _ = try SetBlur(clip: "a", amount: 10, region: m).apply(to: &d) }
                }
            }
        }
        let r = Blur.amountRange
        #expect(try bounds(SetBlur.paramsSchema, "amount") == [0, r.upperBound])
        for amount in [r.lowerBound, r.upperBound] {
            var d = doc
            _ = try SetBlur(clip: "a", amount: amount).apply(to: &d)
            #expect(d.clip("a")?.clip.blur == Blur(amount: amount))
        }
        var d = doc
        #expect(throws: KernelError.self) { _ = try SetBlur(clip: "a", amount: r.upperBound + 1).apply(to: &d) }
    }

    /// 静态图片段的长短不受素材时长限制，没有声音。没有效果的片段、不是静态图的素材编码出来和以前一样。
    @Test func stillImagesAndOldEncodingsStayTheSame() throws {
        var doc = Document()
        var still = importAsset("p", duration: second / 30)
        still.asset.media.still = true
        still.asset.media.hasAudio = false
        _ = try still.apply(to: &doc)
        _ = try InsertClip(track: "v2", clip: clip("s", start: 0, length: 60 * second, asset: "p")).apply(to: &doc)
        #expect(throws: KernelError.self) { _ = try SetVolume(clip: "s", volume: 0).apply(to: &doc) }
        #expect(String(decoding: try CanonicalJSON.encode(importAsset()), as: UTF8.self).contains("still") == false)
        let plain = clip("a", start: 5, length: 7, sourceIn: 3)
        #expect(try CanonicalJSON.string(plain) == #"{"asset":"a1","id":"a","in":3,"out":10,"start":5}"#)
    }

    /// add_text 不给位置时，解码就写上 500、500（以前界面加字写死的位置）：和老写法 title.x、y 放出的片段一样。
    @Test func addTextWithoutPositionIsWrittenExplicitly() throws {
        let registry = CommandRegistry.standard
        let bare = #"{"track":"t1","id":"t","start":0,"end":1000,"title":{"text":"字","size":96}}"#
        let legacy = #"{"track":"t1","id":"t","start":0,"end":1000,"title":{"text":"字","x":500,"y":500,"size":96}}"#
        let command = try registry.decode(name: "add_text", params: Data(bare.utf8))
        #expect(try CanonicalJSON.string(command).contains(#""x":500,"y":500"#))
        var a = Document(), b = Document()
        _ = try command.apply(to: &a)
        _ = try registry.decode(name: "add_text", params: Data(legacy.utf8)).apply(to: &b)
        #expect(a == b && a.clip("t")?.clip.value(.x, at: 0) == 500 && a.clip("t")?.clip.value(.y, at: 0) == 500)
    }

    /// clip-v4 的工程，标题位置在 title.x、y：打开时先留底再升到当前格式（clip-v6）；位置读进 transform，渲染位置不变；
    /// 按命令重放也对得上；旧日志行一个字节不改，新写的日志用新写法。
    @Test func v4TitlesKeepTheirPositionAfterUpgrade() async throws {
        let path = try scratchDirectory("v4-titles") + "/p.sqlite"
        let engine = try Engine.open(path, options: StoreOptions(snapshotEvery: 1000))
        _ = try await engine.perform(AddText(track: "t1", id: "t", start: 0, end: second, title: Title(text: "片头", size: 64),
                                             x: 300, y: 850), actor: "user")
        await engine.close()
        // 改回 clip-v4 的写法：位置在 title 里，没有 transform、没有顶层 x、y。
        try rawExec(path, """
            UPDATE journal SET
              params = json_set(json_remove(params, '$.x', '$.y'), '$.title.x', 300, '$.title.y', 850),
              diff = json_set(json_remove(diff, '$.a[0].c.transform'), '$.a[0].c.title.x', 300, '$.a[0].c.title.y', 850);
            UPDATE meta SET value = 'clip-v4' WHERE key = 'diff_format';
            """, durable: false)
        let oldRow = "SELECT count(*) FROM journal WHERE seq = 1 AND instr(diff, '\"x\":300') > 0 AND instr(diff, 'transform') = 0"
        #expect(try rawInt(path, oldRow) == 1)

        let upgraded = try Engine.open(path)
        let t = try #require(await upgraded.document().clip("t")?.clip)
        #expect(t.transform == Transform(x: 300, y: 850) && t.value(.x, at: 0) == 300 && t.value(.y, at: 0) == 850)
        #expect(t.title == Title(text: "片头", size: 64))
        _ = try await upgraded.perform(SetTransform(clip: "t", opacity: 500), actor: "user")
        await upgraded.close()
        #expect(try rawInt(path, "SELECT count(*) FROM meta WHERE key = 'diff_format' AND value = 'clip-v6'") == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: FormatBackup.directory(for: path))
            .contains { $0.hasPrefix("clip-v4-") })
        #expect(try rawInt(path, oldRow) == 1)
        #expect(try rawInt(path, "SELECT count(*) FROM journal WHERE seq = 2 AND instr(diff, '\"transform\"') > 0") == 1)
        let (rebuilt, _) = try Engine.rebuild(path, mode: .command, useSnapshot: false)
        #expect(rebuilt.clip("t")?.clip.transform == Transform(x: 300, y: 850, opacity: 500))
    }

    /// 画布：差异里改画布能撤回、波及整条时间线；文档编码带着它。没定画布时照老规则算：用到的带画面素材转正后的
    /// 最大宽高、最高帧率，静态图不算帧率；登记了没用到的素材不算。
    @Test func canvasFieldAndTheOldRule() throws {
        var doc = try withAsset()  // a1：3840×2160、转 90 度、30 帧
        #expect(doc.renderCanvas == nil)
        var wide = importAsset("w")
        wide.asset.media.width = 4000
        wide.asset.media.rotation = 0
        wide.asset.media.frameDuration = second / 60
        _ = try wide.apply(to: &doc)  // 没用到，不算
        // 老工程（定画布之前放的片段）：直接套不带画布的差异，insert_clip 现在会顺带定画布。
        try doc.apply(Diff(addedTrack: "v1", added: [Placed(track: "v1", clip: clip("a", start: 0, length: second))]))
        #expect(doc.renderCanvas == Canvas(width: 2160, height: 3840, frameDuration: FrameDuration(value: 1, timescale: 30)))
        try doc.apply(Diff(addedTrack: "v2", added: [Placed(track: "v2", clip: clip("w", start: 0, length: second, asset: "w"))]))
        #expect(doc.renderCanvas == Canvas(width: 4000, height: 3840, frameDuration: FrameDuration(value: 1, timescale: 60)))

        let fixed = Canvas(width: 1080, height: 1920, frameDuration: FrameDuration(value: 1001, timescale: 30000))
        let change = Diff(canvas: CanvasChange(old: nil, new: fixed))
        #expect(change.timeRange == 0..<Ticks.max)
        let before = doc
        try change.apply(to: &doc)
        #expect(doc.renderCanvas == fixed)
        #expect(try JSONDecoder().decode(Document.self, from: CanonicalJSON.encode(doc)) == doc)
        #expect(throws: KernelError.self) { try change.apply(to: &doc) }  // old 对不上现状
        var odd = doc
        #expect(throws: KernelError.self) {
            try Diff(canvas: CanvasChange(old: fixed, new: Canvas(width: 1081, height: 1920, frameDuration: fixed.frameDuration)))
                .apply(to: &odd)
        }
        try change.inverted().apply(to: &doc)
        #expect(doc == before)
    }
}
