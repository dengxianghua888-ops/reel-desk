// 调色（Grade.swift）：LUT 当素材登记（格子边长在范围里，没有画面、声音、时长），不能放上时间线；set_lut 给一组
// 片段一步套上或去掉，已经是这样的不动，没画面的、没登记的、不是 LUT 的、强度超范围的都拒；套着的 LUT 去不掉登记，
// 草稿冲突也认得它。
import Foundation
@testable import Kernel
import Testing

@Suite struct GradeTests {
    @Test func lutIsAnAssetThatNeverGoesOnTheTimeline() throws {
        var doc = try withAsset()
        _ = try importLUT().apply(to: &doc)
        let media = try #require(doc.assets["l1"]).media
        #expect(String(decoding: try CanonicalJSON.encode(media), as: UTF8.self).contains(#""lut":33"#))
        #expect(try JSONDecoder().decode(MediaInfo.self, from: CanonicalJSON.encode(media)) == media)
        #expect(!String(decoding: try CanonicalJSON.encode(doc.assets["a1"]!.media), as: UTF8.self).contains("lut"))

        let bad: [(inout MediaInfo) -> Void] = [{ $0.lut = 1 }, { $0.lut = 257 }, { $0.width = 2 }, { $0.height = 2 },
                                                { $0.duration = 1 }, { $0.hasAudio = true }]
        for change in bad {
            var copy = doc
            #expect(throws: KernelError.self) { _ = try importLUT("l2", change: change).apply(to: &copy) }
        }
        for size in [2, 256] {
            var copy = doc
            _ = try importLUT("l2", size: size).apply(to: &copy)
        }
        do {
            _ = try InsertClip(track: "v1", clip: clip("x", start: 0, length: 1, asset: "l1")).apply(to: &doc)
            Issue.record("LUT 不该放上时间线")
        } catch let KernelError.invalid(message) {
            #expect(message.contains("是 LUT"), "\(message)")
        }
    }

    /// a、b 是 v1 上的素材片段，t 是标题，m 是纯音频。
    func graded() throws -> Document {
        var doc = try withAsset()
        var music = importAsset("m")
        music.asset.media.width = 0
        music.asset.media.height = 0
        let setup: [any EditCommand] = [
            importLUT(), importLUT("l2"), music,
            InsertClip(track: "v1", clip: clip("a", start: 0, length: 2 * second)),
            InsertClip(track: "v1", clip: clip("b", start: 2 * second, length: 2 * second)),
            InsertClip(track: "v2", clip: clip("m", start: 0, length: 2 * second, asset: "m")),
            AddText(track: "t1", id: "t", start: 0, end: second, title: Title(text: "标题", size: 64), x: 500, y: 500),
        ]
        for c in setup { _ = try c.apply(to: &doc) }
        return doc
    }

    @Test func setLUTGradesAGroupInOneStep() throws {
        var doc = try graded()
        let diff = try SetLUT(clips: ["a", "b"], lut: "l1", amount: 600).apply(to: &doc)
        #expect(diff.removed.map(\.clip.id) == ["a", "b"])
        #expect(diff.added.allSatisfy { $0.clip.grade == Grade(lut: "l1", amount: 600) })
        #expect(diff.clipAssets == ["a1", "l1"] && doc.uses["l1"] == 2)
        let lut = try #require(doc.assets["l1"])
        var copy = doc
        #expect(throws: KernelError.self) { try Diff(removedAssets: [lut]).apply(to: &copy) }  // 还套着

        // 已经是这样的不动；标题有画面，能套。
        let more = try SetLUT(clips: ["a", "t"], lut: "l1", amount: 600).apply(to: &doc)
        #expect(more.added.map(\.clip.id) == ["t"])
        let refused: [(SetLUT, String)] = [
            (SetLUT(clips: [], lut: "l1"), "没给片段"),
            (SetLUT(clips: ["a", "a"], lut: "l2"), "重复"),
            (SetLUT(clips: ["a", "nope"], lut: "l2"), "nope 不存在"),
            (SetLUT(clips: ["b", "m"], lut: "l2"), "没有画面，不能套 LUT"),
            (SetLUT(clips: ["a"], lut: "a1"), "不是 LUT"),
            (SetLUT(clips: ["a"], lut: "zz"), "没登记"),
            (SetLUT(clips: ["a"], lut: "l1", amount: 1001), "强度"),
            (SetLUT(clips: ["a"], lut: "l1", amount: -1), "强度"),
            (SetLUT(clips: ["a", "b", "t"], lut: "l1", amount: 600), "没有改动"),
        ]
        for (command, words) in refused {
            var copy = doc
            do {
                _ = try command.apply(to: &copy)
                Issue.record("应当拒：\(command)")
            } catch let KernelError.invalid(message) {
                #expect(message.contains(words), "\(message)")
                #expect(copy == doc)
            }
        }
        // 去掉：一个都不套了，登记就能去掉。强度 0 和 1000 都在范围里。
        _ = try SetLUT(clips: ["a", "b"], lut: "l2", amount: 0).apply(to: &doc)
        _ = try SetLUT(clips: ["t"], lut: "l2", amount: 1000).apply(to: &doc)
        #expect(doc.uses["l1"] == nil && doc.uses["l2"] == 3)
        try Diff(removedAssets: [lut]).apply(to: &doc)
        _ = try SetLUT(clips: ["a", "b", "t"], lut: "").apply(to: &doc)
        #expect(doc.uses["l2"] == nil && doc.clip("t")?.clip.grade == nil)
    }

    /// amount 不给是 1000。草稿改过的片段套的 LUT 在基线之后换了文件，算冲突（和原片一样）。
    @Test func paramsAndDraftConflicts() throws {
        let decoded = try CommandRegistry.standard.decode(name: "set_lut", params: Data(#"{"clips":["a"],"lut":"l1"}"#.utf8))
        #expect((decoded as? SetLUT)?.amount == 1000)

        var base = try graded()
        let step = try SetLUT(clips: ["a"], lut: "l1").apply(to: &base)
        var current = base
        _ = try relink("l1").apply(to: &current)
        let steps = [Draft.Step(command: SetLUT(clips: ["a"], lut: "l1"), name: SetLUT.name, params: "", diff: step,
                                diffText: "")]
        #expect(DraftCheck.relinked(steps, draft: base, current: current)?.target == "l1")
    }
}
