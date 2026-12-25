// 失败不改文档（不变量第 4、5 条）：登记表里每条命令造几种不合法的参数，经引擎执行都要抛错，
// 之后文档和抛错前相等、日志条数不变；差异在任何一步套不上，前面做过的步骤都要撤回。
import Foundation
import Kernel
import Testing

@Suite struct AtomicityTests {
    /// v1：a [0,5) b [5,8) c [10,12)；v2：d [6,9)；t1：文字 t [0,2)。b 在素材时间 0 有一个不透明度关键帧。
    /// 登记了 LUT l1。
    static let setup: [any EditCommand] = [
        importAsset(), importLUT(),
        InsertClip(track: "v1", clip: clip("a", start: 0, length: 5 * second)),
        InsertClip(track: "v1", clip: clip("b", start: 5 * second, length: 3 * second)),
        InsertClip(track: "v1", clip: clip("c", start: 10 * second, length: 2 * second)),
        InsertClip(track: "v2", clip: clip("d", start: 6 * second, length: 3 * second)),
        AddText(track: "t1", id: "t", start: 0, end: 2 * second, title: Title(text: "标题", size: 64), x: 500, y: 900),
        SetKeyframe(clip: "b", property: .opacity, t: 0, v: 0),
    ]

    /// 每条命令的不合法情形。加了新命令要在这里补，否则下面的测试失败。
    static let invalid: [String: [any EditCommand]] = [
        "import_asset": [
            importAsset("a1"),  // 已登记
            importAsset("z", duration: 0),
        ],
        "relink_asset": [
            relink("zz"),  // 没登记
            relink("a1", size: 1),  // 大小不一样，没带 force
            relink("a1", fingerprint: "ff", force: true, reason: " "),  // force 没写原因
            { () -> RelinkAsset in  // 登记的已经是这个文件
                let a = importAsset().asset
                return RelinkAsset(id: a.id, path: a.path, bookmark: a.bookmark, size: a.size, modified: a.modified,
                                   fingerprint: a.fingerprint)
            }(),
        ],
        "insert_clip": [
            InsertClip(track: "v1", clip: clip("n", start: 4 * second, length: 2 * second)),  // 压到 a、b
            InsertClip(track: "v3", clip: clip("a", start: 0, length: second)),  // id 重复（别的轨道）
            InsertClip(track: "v3", clip: clip("n", start: 0, length: 121 * second)),  // 超过素材时长
            InsertClip(track: "", clip: clip("n", start: 0, length: second)),
            InsertClip(track: "v3", clip: clip("n", start: 0, length: second, asset: "x")),  // 素材没登记
        ],
        "split_clip": [
            SplitClip(clip: "a", at: 0, newID: "n"),
            SplitClip(clip: "a", at: second, newID: "b"),
            SplitClip(clip: "nope", at: second, newID: "n"),
        ],
        "delete_clip": [DeleteClip(clip: "nope", ripple: true)],
        "move_clip": [
            MoveClip(clip: "a", track: "v1", start: 6 * second),  // 压到 b
            MoveClip(clip: "a", track: "v9", start: 0),
            MoveClip(clip: "a", track: "v2", start: -1),
        ],
        "trim_clip": [
            TrimClip(clip: "a", edge: .outPoint, by: second, ripple: false),  // 压到 b
            TrimClip(clip: "a", edge: .outPoint, by: 200 * second, ripple: true),  // 超过素材时长
            TrimClip(clip: "c", edge: .inPoint, by: -20 * second, ripple: true),  // 入点为负
            TrimClip(clip: "a", edge: .inPoint, by: 0, ripple: false),
        ],
        "ripple_delete": [
            RippleDelete(start: 50 * second, end: 60 * second, newID: "n"),  // 没有可删的
            RippleDelete(start: 0, end: second, tracks: ["v1", "v1"], newID: "n"),
            RippleDelete(start: 0, end: second, tracks: ["v9"], newID: "n"),
            RippleDelete(start: 0, end: 0, newID: "n"),
        ],
        "edit_text": [
            EditText(clip: "nope", text: "x"),  // 不存在
            EditText(clip: "a", text: "x"),  // 不是标题
            EditText(clip: "t", text: "标题"),  // 和原来一样
            EditText(clip: "t", text: ""),
        ],
        "add_text": [
            AddText(track: "t1", id: "n", start: second, end: 3 * second, title: Title(text: "x", size: 9), x: 0, y: 0),
            AddText(track: "t1", id: "n", start: 5 * second, end: 6 * second, title: Title(text: "", size: 9), x: 0, y: 0),
            AddText(track: "t1", id: "t", start: 5 * second, end: 6 * second, title: Title(text: "x", size: 9), x: 0, y: 0),
            AddText(track: "t1", id: "n", start: 5 * second, end: 6 * second, title: Title(text: "x", size: 9), x: 3001),
        ],
        "set_transform": [
            SetTransform(clip: "nope", x: 0),
            SetTransform(clip: "a"),  // 没给要改的
            SetTransform(clip: "a", x: 500, scale: 1000),  // 和原来一样
            SetTransform(clip: "a", x: -2001),
            SetTransform(clip: "a", rotation: 36001),
            SetTransform(clip: "b", opacity: 300),  // 有关键帧
        ],
        "set_volume": [
            SetVolume(clip: "a", volume: 4001),
            SetVolume(clip: "a", volume: 1000),  // 和原来一样
            SetVolume(clip: "t", volume: 500),  // 标题没有声音
            SetVolume(clip: "nope", volume: 500),
        ],
        "set_keyframe": [
            SetKeyframe(clip: "a", property: .scale, t: -1, v: 1000),
            SetKeyframe(clip: "a", property: .opacity, t: 0, v: 1001),
            SetKeyframe(clip: "b", property: .opacity, t: 0, v: 0),  // 和原来一样
            SetKeyframe(clip: "t", property: .volume, t: 0, v: 500),  // 标题没有声音
            SetKeyframe(clip: "nope", property: .x, t: 0, v: 0),
        ],
        "set_mask": [
            SetMask(clip: "nope", mask: Mask(shape: .rect, x: 500, y: 500, w: 500, h: 500)),
            SetMask(clip: "a", mask: Mask(shape: .rect, x: 500, y: 500, w: 0, h: 500)),
            SetMask(clip: "a", mask: Mask(shape: .ellipse, x: 500, y: 500, w: 500, h: 500, feather: 501)),
        ],
        "remove_mask": [
            RemoveMask(clip: "a"),  // 没有蒙版
            RemoveMask(clip: "nope"),
        ],
        "set_blur": [
            SetBlur(clip: "a", amount: 101),
            SetBlur(clip: "a", amount: -1),
            SetBlur(clip: "a", amount: 0),  // 本来就没有模糊
            SetBlur(clip: "a", amount: 20, region: Mask(shape: .rect, x: 2001, y: 0, w: 10, h: 10)),
        ],
        "set_lut": [
            SetLUT(clips: [], lut: "l1"),
            SetLUT(clips: ["a", "a"], lut: "l1"),
            SetLUT(clips: ["a", "nope"], lut: "l1"),  // 前一个能套，整条不生效
            SetLUT(clips: ["a"], lut: "a1"),  // 不是 LUT
            SetLUT(clips: ["a"], lut: "l1", amount: 1001),
            SetLUT(clips: ["a"], lut: ""),  // 本来就没套
        ],
        "set_transition": [
            SetTransition(clip: "b", kind: .dissolve, duration: 1),  // 短于一帧
            SetTransition(clip: "b", kind: .dissolve, duration: 3 * second + 1),  // 比 b 长
            SetTransition(clip: "c", kind: .wipeUp, duration: 3 * second),  // 淡入，比 c 长
            SetTransition(clip: "a", kind: nil),  // 没有转场
            SetTransition(clip: "nope", kind: .dissolve, duration: second),
        ],
        "set_canvas": [
            SetCanvas(width: 2160, height: 3840),  // 和第一次插入定下的一样
            SetCanvas(width: 1081, height: 1920),
            SetCanvas(width: 8194, height: 1920),
            SetCanvas(width: 1920, height: 1080, frameDuration: FrameDuration(value: 1, timescale: 241)),
            SetCanvas(width: 1920, height: 1080, frameDuration: FrameDuration(value: 0, timescale: 30)),
        ],
        "remove_keyframe": [
            RemoveKeyframe(clip: "b", property: .opacity, t: 1),  // 那个时间没有
            RemoveKeyframe(clip: "a", property: .opacity, t: 0),
            RemoveKeyframe(clip: "nope", property: .opacity, t: 0),
        ],
    ]

    @Test func everyCommandFailsWithoutChangingAnything() async throws {
        #expect(Set(Self.invalid.keys) == Set(CommandRegistry.standard.names), "登记表里有命令没有不合法情形")
        let engine = try Engine.open(try scratchDirectory("atomic") + "/p.sqlite")
        for command in Self.setup { _ = try await engine.perform(command, actor: "user") }
        let before = await engine.document()
        let count = await engine.lastSeq
        for (name, commands) in Self.invalid.sorted(by: { $0.key < $1.key }) {
            for command in commands {
                var copy = before
                #expect(throws: KernelError.self, "\(name)：\(command)") { _ = try command.apply(to: &copy) }
                #expect(copy == before, "\(name) 在内存里失败后改了文档：\(command)")
                await #expect(throws: KernelError.self) { _ = try await engine.perform(command, actor: "agent") }
                #expect(await engine.document() == before, "\(name) 经引擎失败后改了文档：\(command)")
                #expect(await engine.lastSeq == count)
            }
        }
        // 登记之后同样的片段就能放。
        _ = try await engine.perform(importAsset("x", duration: 10 * second), actor: "user")
        let n = clip("n", start: 0, length: second, asset: "x")
        _ = try await engine.perform(InsertClip(track: "v3", clip: n), actor: "user")
        await engine.close()
    }

    /// 差异在每一步失败，前面做过的步骤都撤回。其中平移那一例：往前平移之后，前面没动的 b 的起点
    /// 落在「平移起点加平移量」之后，按时间重找会把 b 也挪回去，必须按下标撤回。
    @Test func diffRollsBackEveryStepOnFailure() throws {
        var doc = Document()
        for command in Self.setup { _ = try command.apply(to: &doc) }
        let before = doc
        let a = try #require(doc.clip("a")).clip, b = try #require(doc.clip("b")).clip
        let c = try #require(doc.clip("c")).clip
        let newAsset = importAsset("y").asset
        let overlap = Placed(track: "v1", clip: clip("n", start: 0, length: second))
        let cases: [Diff] = [
            Diff(addedAssets: [newAsset], addedTrack: "v1"),  // 轨道已存在
            Diff(relinked: [Relink(old: importAsset().asset, new: relink("a1").apply(asset: importAsset().asset))],
                 addedTrack: "v1"),  // 换了文件，轨道已存在
            Diff(addedTrack: "v5", removed: [Placed(track: "v1", clip: a)],
                 shifts: [Shift(track: "v1", from: 5 * second, by: -5 * second, count: 1)]),  // 实际 2 个
            Diff(shifts: [Shift(track: "v1", from: 6 * second, by: -2 * second, count: 1)],  // c 挪到 [8,10)
                 added: [overlap]),  // 压到 a；b 的起点 5 秒在 6 - 2 = 4 秒之后
            Diff(removed: [Placed(track: "v1", clip: b), Placed(track: "v1", clip: c)],
                 added: [Placed(track: "v1", clip: clip("m", start: 5 * second, length: second))],
                 removedTrack: "v1"),  // 轨道不空
            Diff(removed: [Placed(track: "v1", clip: a)], removedAssets: [importAsset().asset]),  // b、c 还在用
            Diff(removed: [Placed(track: "v1", clip: a), Placed(track: "v1", clip: a)]),  // 同一个拿两次
            Diff(added: [Placed(track: "v3", clip: clip("p", start: 0, length: second)),
                         Placed(track: "v3", clip: clip("p", start: 2 * second, length: second))]),  // 轨道不存在
            Diff(added: [Placed(track: "v1", clip: clip("p", start: 20 * second, length: second)),
                         Placed(track: "v1", clip: clip("p", start: 22 * second, length: second))]),  // id 重复
        ]
        for diff in cases {
            #expect(throws: KernelError.self, "\(diff)") { try diff.apply(to: &doc) }
            #expect(doc == before, "差异失败后文档变了：\(diff)")
            // 索引也没乱：每个片段都还找得到、轨道里的位置对。
            for track in doc.tracks {
                for clip in track.clips { #expect(doc.clip(clip.id)?.track == track.id) }
            }
        }
        // 同一份文档接着改照常。
        _ = try SplitClip(clip: "a", at: second, newID: "a2").apply(to: &doc)
        #expect(doc.clipCount == before.clipCount + 1)
    }
}
