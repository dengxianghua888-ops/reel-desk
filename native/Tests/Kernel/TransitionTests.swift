// 转场（Transitions.swift）：窗口以切点为中心，两边各自停不停帧（两边有余量、只有一边有、两边都没有，正好够的不算）；
// 标题、静态图不停帧；没有紧挨着的前片是淡入；set_transition 拒短于一帧、比前片或本片长、和相邻切点的窗口重叠；
// 之后的剪辑不因转场报错，放不下时不生效；分割、波纹删除切出来的新片段不带转场；变更流并上改前改后牵动的转场窗口；
// 调色和转场经日志按命令、按差异重放和重开都一样，库是 clip-v6。
import Foundation
@testable import Kernel
import Testing

@Suite struct TransitionTests {
    /// v1 上紧挨着的 A [0, lengthA)、B [lengthA, lengthA + 4s)，各自从素材 a1（120 秒）的 aIn、bIn 取。
    func cut(aIn: Ticks, bIn: Ticks, lengthA: Ticks = 4 * second) throws -> Document {
        var doc = try withAsset()
        _ = try InsertClip(track: "v1", clip: clip("A", start: 0, length: lengthA, sourceIn: aIn)).apply(to: &doc)
        _ = try InsertClip(track: "v1", clip: clip("B", start: lengthA, length: 4 * second, sourceIn: bIn)).apply(to: &doc)
        return doc
    }

    /// 2 秒的转场在 4 秒处：A 要出点后 1 秒（入点 115 秒正好够），B 要入点前 1 秒（入点 1 秒正好够）。
    @Test(arguments: [(115 * second, second, false, false), (115 * second + 1, second, true, false),
                      (115 * second, second - 1, false, true), (115 * second + 1, 0, true, true)])
    func windowCentresOnTheCut(aIn: Ticks, bIn: Ticks, previousHolds: Bool, clipHolds: Bool) throws {
        var doc = try cut(aIn: aIn, bIn: bIn)
        _ = try SetTransition(clip: "B", kind: .dissolve, duration: 2 * second).apply(to: &doc)
        let w = try #require(doc.transitionWindow(clip: "B"))
        #expect(w.range == 3 * second..<5 * second)
        #expect(w.previous == doc.clip("A")?.clip)
        #expect(w.previousHolds == previousHolds && w.clipHolds == clipHolds)
        #expect(doc.transitionWindow(clip: "A") == nil && doc.transitionWindow(clip: "nope") == nil)
    }

    /// 时长是奇数时前片占少的那半：B 入点前 1 秒正好够，A 出点后要 1 秒多 1 flick，差这 1 flick 就停帧。之后裁开、
    /// 裁短、前片比转场短都不报错，窗口跟着变或不生效，撤销回去又生效。
    @Test func laterEditsNeverFailBecauseOfATransition() throws {
        var doc = try cut(aIn: 115 * second, bIn: second)
        let d = 2 * second + 1
        _ = try SetTransition(clip: "B", kind: .wipeLeft, duration: d).apply(to: &doc)
        let centred = try #require(doc.transitionWindow(clip: "B"))
        #expect(centred.range == 3 * second..<3 * second + d && centred.previousHolds && !centred.clipHolds)

        let apart = try TrimClip(clip: "A", edge: .outPoint, by: -second, ripple: false).apply(to: &doc)
        #expect(doc.transitionWindow(clip: "B") == TransitionWindow(range: 4 * second..<4 * second + d, previous: nil,
                                                                    previousHolds: false, clipHolds: false))
        try apart.inverted().apply(to: &doc)
        #expect(doc.transitionWindow(clip: "B") == centred)

        for edit in [TrimClip(clip: "B", edge: .outPoint, by: -2 * second, ripple: false),  // B 比转场短
                     TrimClip(clip: "A", edge: .inPoint, by: 2 * second, ripple: false)] {  // 紧挨着的 A 比转场短
            let diff = try edit.apply(to: &doc)
            #expect(doc.transitionWindow(clip: "B") == nil && doc.clip("B")?.clip.transition != nil)
            try diff.inverted().apply(to: &doc)
            #expect(doc.transitionWindow(clip: "B") == centred)
        }
        // 正好和两边一样长还放得下。
        var tight = try cut(aIn: 0, bIn: 0)
        _ = try SetTransition(clip: "B", kind: .dissolve, duration: 4 * second).apply(to: &tight)
        #expect(tight.transitionWindow(clip: "B")?.range == 2 * second..<6 * second)
    }

    /// 标题、静态图没有时间：入点 0、出点后没有素材也不算停帧。没有紧挨着的前片（中间空着）是淡入。
    @Test func titlesStillsAndGapsHoldNothing() throws {
        var doc = try withAsset()
        var photo = importAsset("p")
        photo.asset.media.still = true
        _ = try photo.apply(to: &doc)
        _ = try AddText(track: "t1", id: "T", start: 0, end: 2 * second, title: Title(text: "标题", size: 64), x: 500,
                        y: 500).apply(to: &doc)
        _ = try InsertClip(track: "t1", clip: clip("S", start: 2 * second, length: 200 * second, asset: "p")).apply(to: &doc)
        _ = try InsertClip(track: "t1", clip: clip("G", start: 203 * second, length: 2 * second)).apply(to: &doc)
        for id in ["S", "G"] { _ = try SetTransition(clip: id, kind: .dipToBlack, duration: 2 * second).apply(to: &doc) }
        let s = try #require(doc.transitionWindow(clip: "S"))
        #expect(s.previous?.id == "T" && !s.previousHolds && !s.clipHolds && s.range == second..<3 * second)
        #expect(doc.transitionWindow(clip: "G") == TransitionWindow(range: 203 * second..<205 * second, previous: nil,
                                                                    previousHolds: false, clipHolds: false))
    }

    /// 设的时候把关，消息写清是哪一条、碰的是哪个片段；正好一帧、窗口首尾相接的可以。
    @Test func setTransitionRefusesWhatDoesNotFit() throws {
        var doc = try cut(aIn: 0, bIn: 0, lengthA: second)  // A [0,1s) B [1s,5s)，画布 30 帧
        for (id, start, kind) in [("X", 0, Transition.Kind.dissolve), ("Y", 4, nil), ("P", 10, nil),
                                  ("Q", 14, .dissolve), ("C", 20, nil)] {
            _ = try InsertClip(track: "v2", clip: clip(id, start: Ticks(start) * second, length: 4 * second)).apply(to: &doc)
            if let kind { _ = try SetTransition(clip: id, kind: kind, duration: id == "X" ? 3 * second : 4 * second).apply(to: &doc) }
        }
        // X 淡入 [0,3s)；Q 以 14 秒为中心 [12s,16s)。
        let frame = second / 30
        let refused: [(SetTransition, [String])] = [
            (SetTransition(clip: "B", kind: .dissolve, duration: frame - 1), ["至少一帧"]),
            (SetTransition(clip: "B", kind: .dissolve, duration: second + 1), ["前面紧挨着的片段 A"]),
            (SetTransition(clip: "C", kind: .dissolve, duration: 4 * second + 1), ["比片段 C"]),
            (SetTransition(clip: "Y", kind: .wipeUp, duration: 2 * second + 2), ["片段 X 开头的转场重叠"]),
            (SetTransition(clip: "P", kind: .wipeDown, duration: 2 * second + 1), ["片段 Q 开头的转场重叠"]),
            (SetTransition(clip: "A", kind: nil), ["没有转场"]),
            (SetTransition(clip: "X", kind: .dissolve, duration: 3 * second), ["没有改动"]),
            (SetTransition(clip: "nope", kind: .dissolve, duration: second), ["不存在"]),
        ]
        for (command, words) in refused {
            var copy = doc
            do {
                _ = try command.apply(to: &copy)
                Issue.record("应当拒：\(command)")
            } catch let KernelError.invalid(message) {
                #expect(words.allSatisfy(message.contains), "\(message)")
            }
        }
        // 还没有画布（只有标题）时按 30 帧算。
        var titles = Document()
        for (id, start) in [("T1", 0), ("T2", 2 * second)] {
            _ = try AddText(track: "t1", id: id, start: start, end: start + 2 * second, title: Title(text: id, size: 64),
                            x: 500, y: 500).apply(to: &titles)
        }
        #expect(throws: KernelError.self) { _ = try SetTransition(clip: "T2", kind: .dissolve, duration: frame - 1).apply(to: &titles) }
        _ = try SetTransition(clip: "T2", kind: .dissolve, duration: frame).apply(to: &titles)
        for ok in [SetTransition(clip: "B", kind: .dissolve, duration: frame), SetTransition(clip: "B", kind: .dissolve, duration: second),
                   SetTransition(clip: "Y", kind: .wipeRight, duration: 2 * second),  // [3s,5s) 接着 X 的 [0,3s)
                   SetTransition(clip: "P", kind: .dissolve, duration: 2 * second), SetTransition(clip: "X", kind: nil)] {
            var copy = doc
            _ = try ok.apply(to: &copy)
        }
    }

    /// 分割、波纹删除切出来的新片段（右半）不带转场；开头被删掉一截、还是原来 id 的照旧带着。
    @Test func newPiecesDoNotInheritTheTransition() throws {
        var doc = try cut(aIn: 0, bIn: 0)
        _ = try SetTransition(clip: "B", kind: .dissolve, duration: second).apply(to: &doc)
        var split = doc
        _ = try SplitClip(clip: "B", at: 6 * second, newID: "B2").apply(to: &split)
        #expect(split.clip("B")?.clip.transition != nil && split.clip("B2")?.clip.transition == nil)
        var spanned = doc
        _ = try RippleDelete(start: 5 * second, end: 6 * second, newID: "r").apply(to: &spanned)
        #expect(spanned.clip("B")?.clip.transition != nil && spanned.clip("r.v1")?.clip.transition == nil)
        var headCut = doc
        _ = try RippleDelete(start: 3 * second, end: 5 * second, newID: "r").apply(to: &headCut)
        #expect(headCut.clip("B")?.clip.transition != nil)
    }

    /// 参数里 kind 写 none 是去掉，不写 duration；不认识的种类解码就报错。时长不是正数的片段放不上。
    @Test func paramsAndBadDurations() throws {
        let registry = CommandRegistry.standard
        let none = SetTransition(clip: "B", kind: nil, duration: second)
        #expect(String(decoding: try CanonicalJSON.encode(none), as: UTF8.self) == #"{"clip":"B","kind":"none"}"#)
        let decoded = try registry.decode(name: "set_transition", params: Data(#"{"clip":"B","kind":"none"}"#.utf8))
        #expect((decoded as? SetTransition)?.kind == nil)
        #expect(throws: KernelError.self) {
            _ = try registry.decode(name: "set_transition", params: Data(#"{"clip":"B","kind":"fade","duration":5}"#.utf8))
        }
        var doc = try cut(aIn: 0, bIn: 0)
        _ = try SetTransition(clip: "B", kind: .dissolve, duration: 3 * second).apply(to: &doc)
        let original = try #require(doc.clip("B")).clip
        var bad = original
        bad.transition?.duration = 0
        let replace = Diff(removed: [Placed(track: "v1", clip: original)], added: [Placed(track: "v1", clip: bad)])
        #expect(throws: KernelError.self) { try replace.apply(to: &doc) }
    }

    /// 变更的时间段并上转场窗口，改前、改后各算一次。A [0,4s)、B [4s,8s)、C [10s,14s)，另一条轨上 D [30s,32s)：B 开头
    /// 2 秒的转场以 4 秒为中心 [3s,5s)，C 隔着空档是淡入 [10s,12s)。改 A 的长度、删 A、给 A 换素材、把 A 挪到另一条轨，
    /// B 开头那一截都在里面；波纹删掉空档让 C 紧挨上 B，C 伸进 B 的那一截也在；去掉 B 的转场，伸进 A 的那一截在。撤销
    /// （反向差异）一样。只看差异都会漏。
    @Test func changeRangeCoversTransitionWindows() throws {
        var doc = try cut(aIn: 0, bIn: 10 * second)
        _ = try importAsset("a2").apply(to: &doc)
        _ = try InsertClip(track: "v1", clip: clip("C", start: 10 * second, length: 4 * second)).apply(to: &doc)
        _ = try InsertClip(track: "v2", clip: clip("D", start: 30 * second, length: 2 * second)).apply(to: &doc)
        for id in ["B", "C"] { _ = try SetTransition(clip: id, kind: .dissolve, duration: 2 * second).apply(to: &doc) }
        let a = try #require(doc.clip("A")).clip
        var swapped = a
        swapped.asset = "a2"
        let replace = Diff(removed: [Placed(track: "v1", clip: a)], added: [Placed(track: "v1", clip: swapped)])
        let cases: [(String, (inout Document) throws -> Diff, Range<Ticks>)] = [
            ("改 A 的长度", { try TrimClip(clip: "A", edge: .outPoint, by: -second, ripple: false).apply(to: &$0) }, 0..<6 * second),
            ("删 A", { try DeleteClip(clip: "A", ripple: false).apply(to: &$0) }, 0..<6 * second),
            ("A 换素材", { try replace.apply(to: &$0); return replace }, 0..<5 * second),
            ("把 A 挪到另一条轨", { try MoveClip(clip: "A", track: "v2", start: 0).apply(to: &$0) }, 0..<6 * second),
            ("成组（采用建议）里删 A", { d in
                let group = Diff(group: [try DeleteClip(clip: "A", ripple: false).apply(to: &d)])
                try group.inverted().apply(to: &d)
                try group.apply(to: &d)
                return group
            }, 0..<6 * second),
            ("波纹删掉 B、C 之间的空档", { try RippleDelete(start: 8 * second, end: 10 * second, newID: "r").apply(to: &$0) },
             7 * second..<Ticks.max),
            // 同轨下一片 C 的窗口照规则也并进来（没变，多算不漏算）。
            ("去掉 B 的转场", { try SetTransition(clip: "B", kind: nil).apply(to: &$0) }, 3 * second..<12 * second),
        ]
        for (name, edit, expected) in cases {
            var copy = doc
            let diff = try edit(&copy)
            #expect(try copy.changeRange(after: diff) == expected, "\(name)")
            #expect(diff.timeRange != expected, "\(name)：只看差异就够了，没测到转场窗口")
            let back = diff.inverted()
            try back.apply(to: &copy)
            #expect(try copy.changeRange(after: back) == expected, "撤销\(name)")
            #expect(copy == doc)
        }
    }

    /// 经引擎：调色、转场、分割进日志，按命令重放、按差异重放、重开都和现场一样；库是 clip-v6。
    @Test func journalReplaysGradesAndTransitions() async throws {
        let path = try scratchDirectory("transition") + "/p.sqlite"
        let engine = try Engine.open(path)
        let commands: [any EditCommand] = [
            importAsset(), importLUT(),
            InsertClip(track: "v1", clip: clip("A", start: 0, length: 4 * second, sourceIn: 10 * second)),
            InsertClip(track: "v1", clip: clip("B", start: 4 * second, length: 4 * second)),
            SetLUT(clips: ["A", "B"], lut: "l1", amount: 700),
            SetTransition(clip: "B", kind: .wipeRight, duration: 2 * second),
            SplitClip(clip: "B", at: 6 * second, newID: "B2"),
        ]
        for c in commands { _ = try await engine.perform(c, actor: "user") }
        let graded = await engine.document()
        #expect(graded.transitionWindow(clip: "B")?.clipHolds == true && graded.clip("B2")?.clip.grade?.amount == 700)
        // 变更流发的就是并上转场窗口的时间段，两段窗口也跟着这次提交发出去：A 裁短 1 秒，B 从以 4 秒为中心变成淡入。
        var changes = engine.changes().makeAsyncIterator()
        _ = try await engine.perform(TrimClip(clip: "A", edge: .outPoint, by: -second, ripple: false), actor: "user")
        let change = await changes.next()
        #expect(change?.range == 0..<6 * second)
        #expect(change?.windows == TransitionReach(before: 3 * second..<5 * second, after: 4 * second..<6 * second))
        let live = await engine.document()
        await engine.close()
        for mode in [ReplayMode.command, .diff] {
            #expect(try Engine.rebuild(path, mode: mode, useSnapshot: false).0 == live, "\(mode)")
        }
        let reopened = try Engine.open(path)
        #expect(await reopened.document() == live)
        await reopened.close()
        #expect(try rawInt(path, "SELECT count(*) FROM meta WHERE key = 'diff_format' AND value = 'clip-v6'") == 1)
    }
}
