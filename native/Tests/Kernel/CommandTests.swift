// 插入、分割、删除、移动各自的行为、校验失败时文档不变、差异反向套用等于撤销；登记表的命令说明。
import Foundation
import Kernel
import Testing

@Suite struct CommandTests {
    /// v1：a [0,5) b [5,8) c [10,12)；v2：d [6,9)。
    func sample() throws -> Document {
        var doc = try withAsset()
        _ = try InsertClip(track: "v1", clip: clip("a", start: 0, length: 5 * second)).apply(to: &doc)
        _ = try InsertClip(track: "v1", clip: clip("c", start: 10 * second, length: 2 * second)).apply(to: &doc)
        _ = try InsertClip(track: "v1", clip: clip("b", start: 5 * second, length: 3 * second)).apply(to: &doc)
        _ = try InsertClip(track: "v2", clip: clip("d", start: 6 * second, length: 3 * second)).apply(to: &doc)
        return doc
    }

    /// 套用命令，并核对：差异正向套在旧文档上得到新文档，反向套回去得到旧文档。
    func applyChecked(_ command: some EditCommand, to doc: inout Document) throws -> Diff {
        let before = doc
        let diff = try command.apply(to: &doc)
        var forward = before
        try diff.apply(to: &forward)
        #expect(forward == doc)
        var back = doc
        try diff.inverted().apply(to: &back)
        #expect(back == before)
        return diff
    }

    @Test func insertCreatesTrackAndKeepsOrder() throws {
        let doc = try sample()
        #expect(doc.tracks.map(\.id) == ["v1", "v2"])
        #expect(doc.track("v1")?.clips.map(\.id) == ["a", "b", "c"])
        #expect(doc.clipCount == 4)
        var d = doc
        let diff = try applyChecked(InsertClip(track: "a1", clip: clip("e", start: 0, length: second)), to: &d)
        #expect(diff.addedTrack == "a1")
        #expect(d.tracks.map(\.id) == ["v1", "v2", "a1"])
    }

    @Test func insertRejectsOverlapDuplicatesAndBadShape() throws {
        var doc = try sample()
        let before = doc
        let bad: [InsertClip] = [
            InsertClip(track: "v1", clip: clip("x", start: 4 * second, length: 2 * second)),  // 压到 a、b
            InsertClip(track: "v1", clip: clip("x", start: 9 * second, length: 2 * second)),  // 压到 c
            InsertClip(track: "v3", clip: clip("a", start: 0, length: second)),  // id 重复（别的轨道）
            InsertClip(track: "v3", clip: clip("x", start: 0, length: 0)),  // 出点不大于入点
            InsertClip(track: "v3", clip: clip("x", start: -1, length: second)),  // 位置为负
            InsertClip(track: "", clip: clip("x", start: 0, length: second)),  // 轨道 id 为空
        ]
        for command in bad {
            #expect(throws: KernelError.self) { _ = try command.apply(to: &doc) }
            #expect(doc == before)
        }
        // 紧贴着放不算重叠。
        _ = try applyChecked(InsertClip(track: "v1", clip: clip("x", start: 8 * second, length: 2 * second)), to: &doc)
    }

    @Test func splitKeepsSourceContinuity() throws {
        var doc = try withAsset()
        _ = try InsertClip(track: "v1", clip: clip("a", start: 10 * second, length: 6 * second, sourceIn: 2 * second))
            .apply(to: &doc)
        let diff = try applyChecked(SplitClip(clip: "a", at: 13 * second, newID: "a2"), to: &doc)
        let clips = try #require(doc.track("v1")?.clips)
        #expect(clips == [
            Clip(id: "a", asset: "a1", sourceIn: 2 * second, sourceOut: 5 * second, start: 10 * second),
            Clip(id: "a2", asset: "a1", sourceIn: 5 * second, sourceOut: 8 * second, start: 13 * second),
        ])
        #expect(diff.removed.map(\.clip.id) == ["a"])
        #expect(diff.added.map(\.clip.id) == ["a", "a2"])
    }

    @Test func splitRejectsEdgesAndDuplicateID() throws {
        var doc = try sample()
        let before = doc
        for command in [
            SplitClip(clip: "a", at: 0, newID: "n"),  // 在起点
            SplitClip(clip: "a", at: 5 * second, newID: "n"),  // 在终点
            SplitClip(clip: "a", at: second, newID: "b"),  // 新 id 已存在
            SplitClip(clip: "zz", at: second, newID: "n"),  // 片段不存在
        ] {
            #expect(throws: KernelError.self) { _ = try command.apply(to: &doc) }
            #expect(doc == before)
        }
    }

    @Test func deleteWithoutRippleLeavesGap() throws {
        var doc = try sample()
        _ = try applyChecked(DeleteClip(clip: "b", ripple: false), to: &doc)
        #expect(doc.track("v1")?.clips.map(\.id) == ["a", "c"])
        #expect(doc.clip("c")?.clip.start == 10 * second)
    }

    @Test func rippleDeleteShiftsOnlyLaterClipsOnSameTrack() throws {
        var doc = try sample()
        let diff = try applyChecked(DeleteClip(clip: "a", ripple: true), to: &doc)
        #expect(doc.clip("b")?.clip.start == 0)
        #expect(doc.clip("c")?.clip.start == 5 * second)  // 和 b 之间的 2 秒空隙保留
        #expect(doc.clip("d")?.clip.start == 6 * second)  // 别的轨道不动
        // 后面的片段记成一条平移，不逐个列出。
        #expect(diff.removed.map(\.clip.id) == ["a"])
        #expect(diff.shifts == [Shift(track: "v1", from: 5 * second, by: -5 * second, count: 2)])
        #expect(diff.added.isEmpty)
        // 波纹删最后一个片段，没有东西要平移。
        let tail = try applyChecked(DeleteClip(clip: "c", ripple: true), to: &doc)
        #expect(tail.shifts.isEmpty)
    }

    @Test func shiftCountMismatchIsCorrupt() throws {
        var doc = try sample()
        let bad = Diff(shifts: [Shift(track: "v1", from: 5 * second, by: -second, count: 3)])
        #expect(throws: KernelError.self) { try bad.apply(to: &doc) }
    }

    @Test func moveAcrossTracksAndRejectsOverlap() throws {
        var doc = try sample()
        _ = try applyChecked(MoveClip(clip: "c", track: "v2", start: 0), to: &doc)
        #expect(doc.clip("c")?.track == "v2")
        #expect(doc.track("v2")?.clips.map(\.id) == ["c", "d"])
        // 同轨道内挪一点，和自己原来的位置重叠没关系。
        _ = try applyChecked(MoveClip(clip: "b", track: "v1", start: 6 * second), to: &doc)
        let before = doc
        for command in [
            MoveClip(clip: "a", track: "v2", start: second),  // 压到 c
            MoveClip(clip: "a", track: "nope", start: 0),  // 轨道不存在
            MoveClip(clip: "a", track: "v1", start: -second),  // 位置为负
        ] {
            #expect(throws: KernelError.self) { _ = try command.apply(to: &doc) }
            #expect(doc == before)
        }
    }

    @Test func diffDetectsMismatchedState() throws {
        var doc = try sample()
        var other = doc
        let diff = try SplitClip(clip: "a", at: second, newID: "n").apply(to: &other)
        _ = try MoveClip(clip: "a", track: "v2", start: 20 * second).apply(to: &doc)
        #expect(throws: KernelError.self) { try diff.apply(to: &doc) }
    }

    /// 每条命令都有中文说明和参数说明；编码出的键都在参数说明里，必填的都编码出来了（逐层核对）；
    /// 样例按名字解回来还是同一条命令。
    @Test func registryDescribesEveryCommand() throws {
        let registry = CommandRegistry.standard
        #expect(registry.names == ["add_text", "delete_clip", "edit_text", "import_asset", "insert_clip", "move_clip",
                                   "relink_asset", "remove_keyframe", "remove_mask", "ripple_delete", "set_blur",
                                   "set_canvas", "set_keyframe", "set_lut", "set_mask", "set_transform", "set_transition",
                                   "set_volume", "split_clip", "trim_clip"])
        // 中文动作名：每条都有、互不相同；内核自用的采用建议也查得到。
        let actions = registry.infos.map(\.action)
        #expect(!actions.contains("") && Set(actions).count == actions.count, "\(actions)")
        #expect(registry.action("split_clip") == "分割片段" && registry.action("adopt_draft") == "采用建议")
        #expect(registry.action("nope") == nil)
        for info in registry.infos {
            let sample = try #require(Self.samples[info.name], "\(info.name) 没有样例")
            let schema = try JSONSerialization.jsonObject(with: Data(info.paramsSchema.utf8))
            let encoded = try JSONSerialization.jsonObject(with: CanonicalJSON.encode(sample))
            checkKeys(schema, encoded, info.name)
            #expect(!info.summary.isEmpty && info.undoable)
            let decoded = try registry.decode(name: info.name, params: CanonicalJSON.encode(sample))
            #expect(try CanonicalJSON.encode(decoded) == CanonicalJSON.encode(sample))
        }
        #expect(throws: KernelError.unknownCommand("nope")) {
            _ = try registry.decode(name: "nope", params: Data("{}".utf8))
        }
    }

    static let samples: [String: any EditCommand] = [
        "insert_clip": InsertClip(track: "v1", clip: clip("a", start: 0, length: second)),
        "split_clip": SplitClip(clip: "a", at: 1, newID: "b"),
        "delete_clip": DeleteClip(clip: "a", ripple: true),
        "move_clip": MoveClip(clip: "a", track: "v2", start: 0),
        "import_asset": importAsset(),
        "trim_clip": TrimClip(clip: "a", edge: .inPoint, by: -1, ripple: false),
        "ripple_delete": RippleDelete(start: 0, end: 1, tracks: ["v1"], newID: "n"),
        "add_text": AddText(track: "t1", id: "t", start: 0, end: 1, title: Title(text: "标题", size: 64),
                            x: 500, y: 900),
        "edit_text": EditText(clip: "t", text: "新标题"),
        "relink_asset": relink("a1", size: 1, force: true, reason: "换了盘，重新导出过"),
        "set_transform": SetTransform(clip: "a", x: -200, opacity: 500),
        "set_volume": SetVolume(clip: "a", volume: 0),
        "set_keyframe": SetKeyframe(clip: "a", property: .scale, t: 0, v: 2000, curve: .ease),
        "remove_keyframe": RemoveKeyframe(clip: "a", property: .scale, t: 0),
        "set_mask": SetMask(clip: "a", mask: Mask(shape: .ellipse, x: 500, y: 400, w: 600, h: 800, feather: 30)),
        "remove_mask": RemoveMask(clip: "a"),
        "set_blur": SetBlur(clip: "a", amount: 40, region: Mask(shape: .rect, x: 300, y: 300, w: 200, h: 200, inverted: true)),
        "set_canvas": SetCanvas(width: 1080, height: 1920, frameDuration: FrameDuration(value: 1001, timescale: 30000)),
        "set_lut": SetLUT(clips: ["a", "b"], lut: "l1", amount: 600),
        "set_transition": SetTransition(clip: "b", kind: .wipeLeft, duration: second / 2),
    ]

    func checkKeys(_ schema: Any, _ value: Any, _ path: String) {
        guard let s = schema as? [String: Any], s["type"] as? String == "object" else { return }
        let properties = s["properties"] as? [String: Any] ?? [:]
        let object = value as? [String: Any] ?? [:]
        #expect(Set(object.keys).isSubset(of: Set(properties.keys)), "\(path) 编码出了参数说明里没有的键")
        #expect(Set(s["required"] as? [String] ?? []).isSubset(of: Set(object.keys)), "\(path) 的必填项没编码出来")
        for (key, sub) in properties {
            if let v = object[key] { checkKeys(sub, v, "\(path).\(key)") }
        }
    }
}
