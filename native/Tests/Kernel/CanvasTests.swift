// 画布什么时候定、怎么改：第一个带画面的片段顺带定（一步撤销），之后插什么尺寸、帧率都不变；老工程定成插入前
// 算出来的；宽高取偶数、缩到 8192 以内，帧率对到标准帧率；set_canvas 一步撤销、重开还在、变更流报整条。
import Foundation
@testable import Kernel
import Testing

private func asset(_ id: String, _ w: Int, _ h: Int, rotation: Int = 0, frame: Ticks = second / 30,
                   still: Bool = false) -> ImportAsset {
    var a = importAsset(id)
    a.asset.media.width = w
    a.asset.media.height = h
    a.asset.media.rotation = rotation
    a.asset.media.frameDuration = still ? 0 : frame
    a.asset.media.still = still
    a.asset.media.hasAudio = !still
    return a
}

private func fd(_ value: Int64, _ timescale: Int64) -> FrameDuration { FrameDuration(value: value, timescale: timescale) }

@Suite struct CanvasTests {
    /// 标题、纯音频不定画布；第一个带画面的片段定下来，撤销回到空；之后插竖屏、60 帧的都不变。
    @Test func firstPictureFixesTheCanvas() throws {
        var doc = Document()
        for a in [asset("v", 3840, 2160, rotation: 90, frame: 705_600_000 * 1001 / 30000), asset("m", 0, 0),
                  asset("w", 1920, 1080, frame: second / 60)] { _ = try a.apply(to: &doc) }
        _ = try AddText(track: "t1", id: "t", start: 0, end: second, title: Title(text: "字", size: 64)).apply(to: &doc)
        _ = try InsertClip(track: "a1", clip: clip("m", start: 0, length: second, asset: "m")).apply(to: &doc)
        #expect(doc.canvas == nil)
        let first = try InsertClip(track: "v1", clip: clip("v", start: 0, length: second, asset: "v")).apply(to: &doc)
        let fixed = Canvas(width: 2160, height: 3840, frameDuration: fd(1001, 30000))
        #expect(first.canvas == CanvasChange(old: nil, new: fixed) && doc.canvas == fixed)
        let later = try InsertClip(track: "v2", clip: clip("w", start: 0, length: second, asset: "w")).apply(to: &doc)
        #expect(later.canvas == nil && doc.canvas == fixed)
        try later.inverted().apply(to: &doc)
        try first.inverted().apply(to: &doc)
        #expect(doc.canvas == nil)
    }

    /// 静态图定画布：帧率 30；超过 8192 的等比缩进来，奇数取偶。帧率就近对到标准帧率。
    @Test func stillsAndOddSizesAreNormalized() throws {
        for (w, h, canvas) in [(10000, 6001, Canvas(width: 8192, height: 4916, frameDuration: fd(1, 30))),
                               (1081, 721, Canvas(width: 1080, height: 720, frameDuration: fd(1, 30)))] {
            var doc = Document()
            _ = try asset("p", w, h, still: true).apply(to: &doc)
            _ = try InsertClip(track: "v1", clip: clip("p", start: 0, length: 60 * second, asset: "p")).apply(to: &doc)
            #expect(doc.canvas == canvas)
        }
        #expect(FrameDuration.standard(nearFPS: 23.98) == fd(1001, 24000) && FrameDuration.standard(nearFPS: 59.9) == fd(1001, 60000))
        #expect(FrameDuration.standard(nearFPS: 48) == fd(1, 50) && FrameDuration.standard(nearFPS: 0) == fd(1, 30))
    }

    /// 老工程（定画布之前放的片段，没有 canvas）：下一次插入定成插入前算出来的，不是这条新素材的。
    @Test func oldProjectsKeepTheCanvasTheyHad() throws {
        var doc = Document()
        for a in [asset("o", 1279, 720, frame: second / 25), asset("n", 1080, 1920, frame: second / 60)] {
            _ = try a.apply(to: &doc)
        }
        try doc.apply(Diff(addedTrack: "v1", added: [Placed(track: "v1", clip: clip("o", start: 0, length: second, asset: "o"))]))
        #expect(doc.canvas == nil && doc.renderCanvas?.width == 1279)
        _ = try InsertClip(track: "v2", clip: clip("n", start: 0, length: second, asset: "n")).apply(to: &doc)
        #expect(doc.canvas == Canvas(width: 1278, height: 720, frameDuration: fd(1, 25)))
    }

    /// set_canvas：一步撤销，重开还在，变更流报整条；不给帧长就不变。
    @Test func setCanvasIsOneStepAndSurvivesReopen() async throws {
        let path = try scratchDirectory("canvas") + "/p.sqlite"
        let engine = try Engine.open(path)
        _ = try await engine.perform(importAsset(), actor: "user")
        _ = try await engine.perform(InsertClip(track: "v1", clip: clip("a", start: 0, length: second)), actor: "user")
        let auto = try #require(await engine.document().canvas)
        var changes = engine.changes().makeAsyncIterator()
        _ = try await engine.perform(SetCanvas(width: 1920, height: 1080), actor: "agent:t")
        #expect(await changes.next()?.range == 0..<Ticks.max)
        let set = Canvas(width: 1920, height: 1080, frameDuration: auto.frameDuration)
        #expect(await engine.document().canvas == set)
        await engine.close()
        let reopened = try Engine.open(path)
        #expect(await reopened.document().canvas == set)
        _ = try await reopened.undo(actor: "user")
        #expect(await reopened.document().canvas == auto)
        await reopened.close()
        let (rebuilt, _) = try Engine.rebuild(path, mode: .command, useSnapshot: false)
        #expect(rebuilt.canvas == auto)
    }

    /// set_canvas 的帧长记进日志前约到最简；极大值报错、不崩；约完分母超过 Int32 也报错。帧长换 flick：标准帧率
    /// 正好整除，别的四舍五入，太大不溢出。
    @Test func frameDurationIsReducedAndBounded() async throws {
        let engine = try Engine.open(try scratchDirectory("canvas-frame") + "/p.sqlite")
        func set(_ v: Int64, _ t: Int64) async throws -> Receipt {
            let params = #"{"width":1920,"height":1080,"frameDuration":{"value":\#(v),"timescale":\#(t)}}"#
            return try await engine.perform(name: "set_canvas", params: Data(params.utf8), actor: "agent:t")
        }
        let r = try await set(1_000_000_000_000, 30_000_000_000_000)
        #expect(try await engine.entries(after: r.seq - 1, limit: 1).first?.params
            == #"{"frameDuration":{"timescale":30,"value":1},"height":1080,"width":1920}"#)
        #expect(await engine.document().canvas?.frameDuration == fd(1, 30))
        for (v, t) in [(Int64(1) << 62, (Int64(1) << 62) + 1), (.max - 1, .max), (2_147_483_647, 2_147_483_648)] {
            await #expect(throws: KernelError.self) { _ = try await set(v, t) }
        }
        #expect(await engine.lastSeq == r.seq)
        await engine.close()
        // 以前的版本记进日志、没约分的帧长，重放差异时照样能套上；约完分母还超过 Int32 的套不上
        var doc = Document()
        let old = Canvas(width: 1920, height: 1080, frameDuration: fd(1_000_000_000_000, 30_000_000_000_000))
        try doc.apply(Diff(canvas: CanvasChange(old: nil, new: old)))
        let wide = Canvas(width: 1920, height: 1080, frameDuration: fd(2_147_483_647, 2_147_483_648))
        #expect(throws: KernelError.self) { try doc.apply(Diff(canvas: CanvasChange(old: old, new: wide))) }
        #expect(FrameDuration.standards.map(\.ticks) == [29_429_400, 29_400_000, 28_224_000, 23_543_520, 23_520_000,
                                                          14_112_000, 11_771_760, 11_760_000])
        #expect(FrameDuration.standards.allSatisfy { $0.ticks * $0.timescale == $0.value * TimeBase.perSecond })
        #expect(fd(1, 11).ticks == 64_145_455 && fd(.max, 1).ticks == .max && fd(0, 30).ticks == 0)
    }
}
