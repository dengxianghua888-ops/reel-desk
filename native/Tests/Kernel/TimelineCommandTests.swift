// 裁切、波纹删除一段、加文字、素材登记：各自的行为，校验失败时文档不变，差异反向套用等于撤销；
// 原片身份只读几小段、不改文件。
import Foundation
import Kernel
import Testing

@Suite struct TimelineCommandTests {
    /// v1：a [0,5) b [5,8) c [10,12)（a 从素材第 10 秒起）；v2：d [6,9)。
    func sample() throws -> Document {
        var doc = try withAsset()
        for (track, c) in [("v1", clip("a", start: 0, length: 5 * second, sourceIn: 10 * second)),
                           ("v1", clip("b", start: 5 * second, length: 3 * second)),
                           ("v1", clip("c", start: 10 * second, length: 2 * second)),
                           ("v2", clip("d", start: 6 * second, length: 3 * second))] {
            _ = try InsertClip(track: track, clip: c).apply(to: &doc)
        }
        return doc
    }

    /// 套用命令并核对：差异正向套在旧文档上得到新文档，反向套回去得到旧文档。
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

    func rejects(_ commands: [any EditCommand], on doc: Document) {
        for command in commands {
            var d = doc
            #expect(throws: KernelError.self, "\(command)") { _ = try command.apply(to: &d) }
            #expect(d == doc)
        }
    }

    @Test func trimInAndOutWithAndWithoutRipple() throws {
        var doc = try sample()
        // 不波纹剪掉 b 的开头 1 秒：尾巴不动。
        _ = try applyChecked(TrimClip(clip: "b", edge: .inPoint, by: second, ripple: false), to: &doc)
        #expect(doc.clip("b")?.clip == Clip(id: "b", asset: "a1", sourceIn: second, sourceOut: 3 * second,
                                             start: 6 * second))
        // 波纹剪掉 a 的开头 2 秒：a 开头不动，同轨道后面的前移 2 秒，别的轨道不动。
        let diff = try applyChecked(TrimClip(clip: "a", edge: .inPoint, by: 2 * second, ripple: true), to: &doc)
        #expect(doc.clip("a")?.clip == Clip(id: "a", asset: "a1", sourceIn: 12 * second, sourceOut: 15 * second,
                                             start: 0))
        #expect(doc.track("v1")?.clips.map(\.start) == [0, 4 * second, 8 * second])
        #expect(doc.clip("d")?.clip.start == 6 * second)
        #expect(diff.shifts == [Shift(track: "v1", from: 5 * second, by: -2 * second, count: 2)])
        // 波纹放长 c 的出点：后面没有片段，不平移。
        #expect(try applyChecked(TrimClip(clip: "c", edge: .outPoint, by: second, ripple: true), to: &doc).shifts.isEmpty)
        rejects([
            TrimClip(clip: "a", edge: .outPoint, by: 2 * second, ripple: false),  // 压到 b
            TrimClip(clip: "b", edge: .inPoint, by: -2 * second, ripple: false),  // 往前压到 a，也小于 0
            TrimClip(clip: "a", edge: .outPoint, by: 200 * second, ripple: true),  // 超过素材时长
            TrimClip(clip: "a", edge: .inPoint, by: 3 * second, ripple: false),  // 剪没了
            TrimClip(clip: "a", edge: .inPoint, by: 0, ripple: false),
            TrimClip(clip: "zz", edge: .inPoint, by: 1, ripple: false),
        ], on: doc)
    }

    @Test func rippleDeleteCutsSpansAndClosesTheGap() throws {
        var doc = try sample()
        // 只删 v1 的 [2,6)：a 剩左半 [0,2)，b 剩右半挪到 2，c 前移 4 秒；v2 不动。
        let diff = try applyChecked(RippleDelete(start: 2 * second, end: 6 * second, tracks: ["v1"], newID: "n"),
                                    to: &doc)
        #expect(doc.track("v1")?.clips == [
            Clip(id: "a", asset: "a1", sourceIn: 10 * second, sourceOut: 12 * second, start: 0),
            Clip(id: "b", asset: "a1", sourceIn: second, sourceOut: 3 * second, start: 2 * second),
            Clip(id: "c", asset: "a1", sourceIn: 0, sourceOut: 2 * second, start: 6 * second),
        ])
        #expect(doc.clip("d")?.clip.start == 6 * second)
        #expect(diff.shifts == [Shift(track: "v1", from: 6 * second, by: -4 * second, count: 1)])
        // 全部轨道删 [7,7.5)：v1 的 c 和 v2 的 d 都横跨这一段，各切成两半，右半用 newID.轨道。
        let half = second / 2
        _ = try applyChecked(RippleDelete(start: 7 * second, end: 7 * second + half, newID: "m"), to: &doc)
        #expect(doc.track("v1")?.clips.map(\.id) == ["a", "b", "c", "m.v1"])
        #expect(doc.track("v2")?.clips.map(\.id) == ["d", "m.v2"])
        #expect(doc.clip("m.v2")?.clip == Clip(id: "m.v2", asset: "a1", sourceIn: second + half, sourceOut: 3 * second,
                                                start: 7 * second))
        rejects([
            RippleDelete(start: 50 * second, end: 60 * second, newID: "x"),  // 这一段和后面都没有片段
            RippleDelete(start: 5 * second, end: 5 * second, newID: "x"),
            RippleDelete(start: 0, end: second, tracks: ["v9"], newID: "x"),
            RippleDelete(start: 0, end: second, tracks: ["v1", "v1"], newID: "x"),
            RippleDelete(start: 7 * second + 1, end: 7 * second + 2, tracks: ["v1"], newID: "m"),  // 右半 id m.v1 已存在
        ], on: doc)
    }

    @Test func addTextMakesATitleClip() throws {
        var doc = try sample()
        let title = Title(text: "第一章", size: 72)
        let diff = try applyChecked(AddText(track: "t1", id: "t", start: second, end: 4 * second, title: title,
                                            x: 500, y: 850), to: &doc)
        #expect(diff.addedTrack == "t1")
        #expect(doc.clip("t")?.clip == Clip(id: "t", asset: "", sourceIn: 0, sourceOut: 3 * second, start: second,
                                             title: title, transform: Transform(x: 500, y: 850)))
        // 文字片段照样能分割、裁切。
        _ = try applyChecked(SplitClip(clip: "t", at: 2 * second, newID: "t2"), to: &doc)
        #expect(doc.clip("t2")?.clip.title == title)
        rejects([
            AddText(track: "t1", id: "u", start: 3 * second, end: 5 * second, title: title),  // 和 t2 重叠
            AddText(track: "t1", id: "u", start: 5 * second, end: 5 * second, title: title),
            AddText(track: "t1", id: "u", start: 5 * second, end: 6 * second, title: Title(text: "", size: 9)),
            AddText(track: "t1", id: "u", start: 5 * second, end: 6 * second, title: Title(text: "a", size: 9), x: 3001),
            InsertClip(track: "v1", clip: Clip(id: "u", asset: "a1", sourceIn: 0, sourceOut: 1, start: 90 * second,
                                               title: title)),  // 文字片段不能带素材
        ], on: doc)
    }

    @Test func importAssetRegistersAndGuardsReferences() throws {
        var doc = Document()
        let diff = try applyChecked(importAsset("x", duration: 10 * second), to: &doc)
        #expect(doc.assets["x"]?.media.rotation == 90)
        #expect(diff.addedAssets.map(\.id) == ["x"])
        // 差异 JSON 里书签是 base64。
        #expect(String(decoding: try CanonicalJSON.encode(diff), as: UTF8.self).contains(#""bookmark":"AQID""#))
        rejects([
            importAsset("x"),  // 已登记
            InsertClip(track: "v1", clip: clip("p", start: 0, length: 11 * second, asset: "x")),  // 超过素材时长
        ], on: doc)
        // 还有片段在用的素材，撤掉登记的差异套不上。
        _ = try InsertClip(track: "v1", clip: clip("p", start: 0, length: second, asset: "x")).apply(to: &doc)
        #expect(throws: KernelError.self) { try diff.inverted().apply(to: &doc) }
    }

    @Test func fileIdentityReadsOnlySamplesAndLeavesTheFileAlone() throws {
        let path = try scratchDirectory("identity") + "/原片.mov"
        var bytes = [UInt8](repeating: 0, count: 1 << 20)
        for i in bytes.indices { bytes[i] = UInt8(truncatingIfNeeded: i &* 31) }
        try Data(bytes).write(to: URL(fileURLWithPath: path))
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        let a = try FileIdentity.read(path)
        #expect(a.size == 1 << 20 && a.fingerprint.count == 16)
        #expect(try FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date
                    == attributes[.modificationDate] as? Date)
        #expect(FileIdentity.resolve(a.bookmark)?.path.hasSuffix("/原片.mov") == true)
        // 改正中间一个字节，指纹变；改抽样之外的一个字节，指纹不变（只读三小段）。
        bytes[(1 << 19)] ^= 0xFF
        try Data(bytes).write(to: URL(fileURLWithPath: path))
        let b = try FileIdentity.read(path)
        #expect(b.fingerprint != a.fingerprint)
        bytes[200_000] ^= 0xFF
        try Data(bytes).write(to: URL(fileURLWithPath: path))
        #expect(try FileIdentity.read(path).fingerprint == b.fingerprint)
        #expect(throws: KernelError.self) { _ = try FileIdentity.read(path + ".不存在") }
    }
}
