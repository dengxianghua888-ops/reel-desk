// 意图换成哪条命令：时间线的手势和属性栏的改字各对应一条已登记的内核命令，按当前文档定位，套上去结果对；
// 排着的意图在前面的命令挪过时间线之后照样落在选中的片段上，片段不在了就丢掉；关作品先把排着的做完。
// 撤销提示用命令清单里的动作名；加文字按时间二分找空着的文字轨；按 S 切选中的或播放头下的片段（按帧取整）。
import Foundation
import Kernel
import Testing

private let second = TimeBase.perSecond

private func asset() throws -> ImportAsset {
    let f = try sample("意图素材.mov", bytes: 128)
    return ImportAsset(id: "a", identity: try FileIdentity.read(f.path), media: eightSeconds)
}

/// 视频轨 v1：0–1、2–3、4–5 秒三段；文字轨 t1：0–2 秒一段标题。
private func doc() throws -> Document {
    var d = Document()
    _ = try asset().apply(to: &d)
    for i in 0..<3 {
        let c = Clip(id: "c\(i)", asset: "a", sourceIn: second, sourceOut: 2 * second, start: Ticks(2 * i) * second)
        _ = try InsertClip(track: "v1", clip: c).apply(to: &d)
    }
    _ = try AddText(track: "t1", id: "txt", start: 0, end: 2 * second,
                    title: Title(text: "标题", size: 80), x: 500, y: 500).apply(to: &d)
    return d
}

/// 紧挨着的 a、b、c 三段（0–1、1–2、2–3 秒），每段一条命令。
private func abc() throws -> [any EditCommand] {
    try [asset()] + ["a", "b", "c"].enumerated().map { i, id in
        InsertClip(track: "v1", clip: Clip(id: id, asset: "a", sourceIn: 0, sourceOut: second, start: Ticks(i) * second))
    }
}

private func command(_ i: TimelineIntent, _ d: Document, id: String = "new") -> (any EditCommand)? {
    if case .run(let c) = i.resolve(in: d, newID: { id }) { return c }
    return nil
}

private func dropped(_ i: TimelineIntent, _ d: Document) -> String? {
    if case .drop(let why) = i.resolve(in: d) { return why }
    return nil
}

private func run(_ i: TimelineIntent, _ d: inout Document, id: String = "new") throws {
    let c = try #require(command(i, d, id: id))
    _ = try c.apply(to: &d)
}

private func slice(_ d: Document) -> TimelineSlice { TimelineSlice.make(d, range: 0..<(60 * second), columns: 3000) }

/// 命令链在后台调的结果，收在一起。
private final class Outcomes: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [EditQueue.Outcome] = []
    func add(_ o: EditQueue.Outcome) { lock.withLock { list.append(o) } }
    var all: [EditQueue.Outcome] { lock.withLock { list } }
}

@Suite struct TimelineIntentTests {
    @Test func eachGestureIsOneRegisteredCommand() throws {
        let intents: [(TimelineIntent, String)] = [
            (.move(clip: "c2", track: "v1", by: 2 * second), "move_clip"),
            (.trim(clip: "c1", edge: .outEdge, by: second / 2, ripple: false), "trim_clip"),
            (.split(clip: "c0", offset: second / 2), "split_clip"),
            (.delete(clip: "c1"), "delete_clip"),
            (.rippleDelete(clip: "c1"), "ripple_delete"),
            (.addText(at: 3 * second, text: "新字"), "add_text"),
            (.editText(clip: "txt", text: "改过的字"), "edit_text"),
            (.append(asset: "a", length: second), "insert_clip"),
        ]
        let registry = CommandRegistry.standard
        for (intent, name) in intents {
            var d = try doc()
            let cmd = try #require(command(intent, d))
            #expect(type(of: cmd).name == name)
            #expect(registry.names.contains(name))
            _ = try cmd.apply(to: &d)
        }
    }

    @Test func commandsDoWhatTheGestureShowed() throws {
        var d = try doc()
        try run(.move(clip: "c2", track: "v1", by: 2 * second), &d)
        #expect(d.clip("c2")?.clip.start == 6 * second)
        try run(.trim(clip: "c1", edge: .inEdge, by: second / 4, ripple: false), &d)
        #expect(d.clip("c1")?.clip.start == 2 * second + second / 4)
        #expect(d.clip("c1")?.clip.sourceIn == second + second / 4)
        try run(.split(clip: "c0", offset: second / 2), &d, id: "c0b")
        #expect(d.clip("c0")?.clip.end == second / 2 && d.clip("c0b")?.clip.start == second / 2)
        try run(.rippleDelete(clip: "c2"), &d)
        #expect(d.clip("c2") == nil && d.track("v1")?.end == 3 * second)
        try run(.delete(clip: "c1"), &d)
        #expect(d.clip("c1") == nil)
        try run(.editText(clip: "txt", text: "改过的字"), &d)
        #expect(d.clip("txt")?.clip.title == Title(text: "改过的字", size: 80))
        try run(.append(asset: "a", length: 2 * second), &d, id: "end")
        #expect(d.clip("end")?.track == "v1" && d.clip("end")?.clip.start == second)  // c0b 到 1 秒
    }

    /// 排着的意图轮到时才定位：a、b、c 挨着，连着波纹删 a、b，删掉的正好是 a、b（不是挪到 b 原位的 c）；
    /// 再排一刀切 a，a 已经不在了，这一条丢掉。走真的引擎和命令链。
    @Test func queuedRippleDeletesHitTheSelectedClips() async throws {
        let engine = try Engine.open(try scratchDir().appendingPathComponent("工程.db").path)
        for c in try abc() { _ = try await engine.perform(c, actor: "user") }
        let queue = EditQueue(engine: engine)
        let outcomes = Outcomes()
        queue.enqueue(.rippleDelete(clip: "a")) { outcomes.add($0) }
        queue.enqueue(.rippleDelete(clip: "b")) { outcomes.add($0) }
        queue.enqueue(.split(clip: "a", offset: second / 2)) { outcomes.add($0) }
        queue.enqueue(.split(clip: "c", offset: second / 2)) { outcomes.add($0) }
        await queue.drain()
        let d = await engine.document()
        #expect(d.clip("a") == nil && d.clip("b") == nil)
        #expect(d.clip("c")?.clip.start == 0 && d.clip("c")?.clip.end == second / 2)  // 切在 c 现在的位置上
        #expect(outcomes.all == [.done, .done, .dropped(UIText.clipGone), .done])
        await engine.close()
    }

    /// 关作品（回首页、退出走同一处）：连发几条，紧接着关，日志一条不少；关了以后再来的不收。
    @Test func closingFinishesQueuedEditsFirst() async throws {
        let path = try scratchDir().appendingPathComponent("工程.db").path
        let engine = try Engine.open(path)
        for c in try abc() { _ = try await engine.perform(c, actor: "user") }
        let before = await engine.lastSeq
        let queue = EditQueue(engine: engine)
        let outcomes = Outcomes()
        for _ in 0..<5 { queue.enqueue(.move(clip: "c", track: "v1", by: second)) { outcomes.add($0) } }
        queue.enqueueUndo(redo: false) { outcomes.add($0) }
        await queue.closeEngine()
        queue.enqueue(.delete(clip: "a")) { outcomes.add($0) }
        #expect(outcomes.all == Array(repeating: .done, count: 6) + [.dropped(UIText.workClosed)])
        let reopened = try Engine.open(path)
        #expect(await reopened.lastSeq == before + 6)
        #expect(await reopened.document().clip("c")?.clip.start == 6 * second)
        await reopened.close()
    }

    @Test func intentsWhoseClipIsGoneAreDropped() throws {
        let d = try doc()
        #expect(dropped(.delete(clip: "zz"), d) == UIText.clipGone)
        #expect(dropped(.trim(clip: "zz", edge: .inEdge, by: 1, ripple: false), d) == UIText.clipGone)
        #expect(dropped(.move(clip: "c0", track: "v9", by: 0), d) == UIText.trackGone)
        #expect(dropped(.split(clip: "c0", offset: second), d) == UIText.splitOutside)  // c0 只有 1 秒
        #expect(dropped(.append(asset: "zz", length: second), d) == UIText.assetGone)
        #expect(dropped(.overlay(asset: "zz", length: second, at: 0), d) == UIText.assetGone)
    }

    /// 撤销按钮的提示用内核命令清单里的动作名，界面不自己写对照表。
    @Test func undoHintsNameTheStep() {
        let action = CommandRegistry.standard.action("split_clip")
        #expect(action != nil)
        #expect(UIText.undoHint(action) == "撤销：\(action ?? "") ⌘Z")
        #expect(UIText.redoHint(nil) == "重做 ⌘⇧Z")
    }

    @Test func appendGoesToTheEndOfTheFirstVideoTrack() throws {
        let d = try doc()
        #expect(TimelineIntent.appendPoint(d) == ("v1", 5 * second))
        // 只有文字轨：新开 v1；v1 被文字轨占了就用 v2
        var textOnly = Document()
        #expect(TimelineIntent.appendPoint(textOnly) == ("v1", 0))
        _ = try AddText(track: "v1", id: "t", start: 0, end: second, title: Title(text: "字", size: 10), x: 0, y: 0)
            .apply(to: &textOnly)
        #expect(TimelineIntent.appendPoint(textOnly) == ("v2", 0))
    }

    /// 加文字的轨道按当前文档查，不看切片：标题在 100 秒处（切片外），播放头 99 秒也知道 t1 占着。
    @Test func addTextFindsAFreeTextTrackInTheDocument() throws {
        var d = try doc()
        #expect(TimelineIntent.textTrack(free: 3 * second..<6 * second, in: d) == "t1")
        #expect(TimelineIntent.textTrack(free: second..<4 * second, in: d) == "t2")  // t1 的 0–2 秒占着
        _ = try AddText(track: "t1", id: "far", start: 100 * second, end: 101 * second,
                        title: Title(text: "远处", size: 80), x: 500, y: 500).apply(to: &d)
        #expect(TimelineIntent.textTrack(free: 99 * second..<102 * second, in: d) == "t2")
        #expect(TimelineIntent.textTrack(free: 101 * second..<104 * second, in: d) == "t1")  // 紧接着放得下
        try run(.addText(at: 99 * second, text: "新字"), &d, id: "n")
        #expect(d.clip("n")?.track == "t2" && d.clip("n")?.clip.end == 102 * second)
    }

    @Test func splitAtPlayheadPrefersTheSelectionAndSnapsToFrames() throws {
        let s = slice(try doc())
        let frame = second / 25
        // 播放头在 2.5 秒：选中了 c1 就切 c1（c1 从 2 秒起，12.5 帧取整到 13 帧）
        #expect(TimelineIntent.split(at: 2 * second + second / 2, selected: "c1", in: s)
            == .split(clip: "c1", offset: 13 * frame))
        // 没选中：切最上面那条轨道（v1）在播放头下的片段
        #expect(TimelineIntent.split(at: second / 2, selected: nil, in: s) == .split(clip: "c0", offset: 13 * frame))
        // 选中的不在播放头下：也切播放头下的
        #expect(TimelineIntent.split(at: second / 2, selected: "c2", in: s) == .split(clip: "c0", offset: 13 * frame))
        // 播放头在空隙里，没有可切的
        #expect(TimelineIntent.split(at: 3 * second + second / 2, selected: nil, in: s) == nil)
    }

    @Test func movingOntoAnotherClipDoesNotFit() throws {
        let track = slice(try doc()).tracks[0]
        #expect(TimelineEdit.fits("c2", start: 6 * second, length: second, on: track))
        #expect(TimelineEdit.fits("c2", start: 4 * second + second / 2, length: second, on: track))  // 只压到自己
        #expect(!TimelineEdit.fits("c2", start: 2 * second + second / 2, length: second, on: track))
        #expect(TimelineEdit.fits("c2", start: second, length: second, on: track))                   // 正好填缝
    }
}
