// 组装：时长、段落、空档、叠放、音频空洞的摆放。
import AVFoundation
import CoreMedia
import Foundation
import Kernel
@testable import Media
import Testing

/// 照真实路径造文档：开一个临时工程库，先经 Engine 执行 import_asset 登记 `assets`（探测加内核读身份），
/// 再 insert_clip，拿当前文档的副本。片段引用的素材都要在 `assets` 里。`titles` 在最后放，也可以是带效果的素材片段。
func document(_ clips: [(track: String, id: String, asset: String, in: Double, out: Double, at: Double)],
              assets: [String: URL], titles: [(track: String, clip: Clip)] = []) async throws -> Document {
    let engine = try Engine.open(try Env.scratch("doc").appendingPathComponent("project.db").path)
    for (id, url) in assets.sorted(by: { $0.key < $1.key }) {
        _ = try await engine.perform(try await MediaProbe.importAsset(id: id, path: url.path), actor: "media-tests")
    }
    for c in clips {
        let clip = Clip(id: c.id, asset: c.asset, sourceIn: ticks(c.in), sourceOut: ticks(c.out), start: ticks(c.at))
        _ = try await engine.perform(InsertClip(track: c.track, clip: clip), actor: "media-tests")
    }
    for t in titles { _ = try await engine.perform(InsertClip(track: t.track, clip: t.clip), actor: "media-tests") }
    let doc = await engine.document()
    await engine.close()
    return doc
}

/// 老工程：同一份文档去掉画布这一项（K-13a 以前存的文档没有它）。
func withoutCanvas(_ doc: Document) throws -> Document {
    var object = try #require(try JSONSerialization.jsonObject(with: try JSONEncoder().encode(doc)) as? [String: Any])
    object["canvas"] = nil
    let old = try JSONDecoder().decode(Document.self, from: try JSONSerialization.data(withJSONObject: object))
    try #require(old.canvas == nil)
    return old
}

/// 一个文字片段：时间线 [at, at + length) 秒。
func title(_ id: String, _ text: String, at: Double, length: Double) -> Clip {
    Clip(id: id, asset: "", sourceIn: 0, sourceOut: ticks(length), start: ticks(at), title: Title(text: text, size: 64),
         transform: Transform(x: 500, y: 850))
}

extension MediaTests {
    @Suite struct CompositionTests {
        @Test func singleTrackSegmentsGapAndDuration() async throws {
            let edit = try await Sample.edit.url()
            let doc = try await document([("v1", "a", "e", 0.5, 1.5, 0), ("v1", "b", "e", 3.0, 4.2, 1.5)], assets: ["e": edit])
            let tl = try await CompositionBuilder().build(doc)
            #expect(tl.duration == ticks(2.7))
            #expect(tl.composition.duration == MediaTime.cmTime(ticks(2.7)))
            #expect(tl.videoComposition == nil)
            #expect(tl.segments.map(\.clip) == ["a", "b"])
            #expect(tl.segments.map(\.start) == [0, ticks(1.5)])

            let video = try #require(try await tl.composition.loadTracks(withMediaType: .video).first)
            let segs = try await video.load(.segments).filter { !$0.isEmpty }
            #expect(segs.map(\.timeMapping.target) == [MediaTime.range(0, second), MediaTime.range(ticks(1.5), ticks(2.7))])
            #expect(segs.map(\.timeMapping.source) == [MediaTime.range(ticks(0.5), ticks(1.5)), MediaTime.range(ticks(3.0), ticks(4.2))])
            #expect(try await tl.composition.loadTracks(withMediaType: .audio).count == 1)
            #expect(tl.audioMix == nil)   // 没调过音量：不挂处理插头，没有音频混合（Volume.swift）
        }

        /// 多轨走合成器：指令按片段起止切段，每段的层从下往上（后面的轨道在上面），空档那段没有层（合成器出黑场）；
        /// 多一条底轨撑满时长。
        @Test func gapsAndTracksLeaveEmptyTimeAndLayerLaterTracksOnTop() async throws {
            let edit = try await Sample.edit.url()
            let rotated = try await Sample.rotated.url()
            let doc = try await document([("v1", "a", "e", 0, 3, 0), ("v2", "c", "r", 0, 1, 1), ("v1", "b", "e", 4, 5, 4)],
                                         assets: ["e": edit, "r": rotated])
            let tl = try await CompositionBuilder().build(doc)
            #expect(tl.duration == 5 * second)
            let vc = try #require(tl.videoComposition)
            // 画面大小和帧长是文档的 renderCanvas：第一条带画面的片段定了画布（横 640×360、30 帧），竖的放进来不改它。
            #expect(doc.canvas != nil && vc.renderSize == CGSize(width: 640, height: 360) && vc.frameDuration == CMTime(value: 1, timescale: 30))
            // 老工程（文档里没有画布这一项）：照以前的规则，横 640×360 和竖 360×640 取外框
            #expect(try await CompositionBuilder().build(try withoutCanvas(doc)).videoComposition?.renderSize == CGSize(width: 640, height: 640))
            let ins = vc.instructions.compactMap { $0 as? CanvasInstruction }
            #expect(ins.map(\.timeRange) == [MediaTime.range(0, second), MediaTime.range(second, 2 * second),
                                             MediaTime.range(2 * second, 3 * second), MediaTime.range(3 * second, 4 * second),
                                             MediaTime.range(4 * second, 5 * second)])
            #expect(ins.map { $0.layers.map(\.clip.id) } == [["a"], ["a", "c"], ["a"], [], ["b"]])   // 第 3–4 秒没有片段：黑场
            let tracks = try await tl.composition.loadTracks(withMediaType: .video)
            #expect(tracks.count == 3)   // v1、v2、底轨
            #expect(ins[1].requiredSourceTrackIDs as? [NSNumber] == [tracks[0].trackID, tracks[1].trackID].map { NSNumber(value: $0) })
        }

        /// 源片音频第 94 包后时间戳空了 512 个采样。片段跨过空洞时要在空洞处切开，空洞在合成里留空，
        /// 之后的声音不能提前（解码器一口气读过去会把空洞吃掉）。
        @Test func audioGapIsKeptOnTheTimeline() async throws {
            let edit = try await Sample.edit.url()
            let doc = try await document([("v1", "a", "e", 0.5, 3.0, 0)], assets: ["e": edit])
            let tl = try await CompositionBuilder().build(doc)
            let audio = try #require(try await tl.composition.loadTracks(withMediaType: .audio).first)
            let segs = try await audio.load(.segments)
            #expect(segs.map(\.isEmpty) == [false, true, false])
            let hole = try #require(segs.count == 3 ? segs[1].timeMapping.target : nil)
            #expect(hole.duration == CMTime(value: 512, timescale: 48000))
            #expect(abs(hole.start.seconds - (Sample.editGapAt - 0.5)) < 0.001)
            #expect(segs[2].timeMapping.target.end == MediaTime.cmTime(ticks(2.5)))

            // 解出来看相位：空洞之前拟合的正弦，跨过空洞后要整体晚 512 个采样才对得上。
            let pcm = try await decodeAudio(tl.composition, mix: tl.audioMix, start: 0, end: 2.5)
            let before = window(pcm, origin: 0, from: 0.2, to: hole.start.seconds - 0.025)   // 空洞前一个包可能被裁掉
            let fit = fitSine(before, t0: 0.5 + 0.2)
            #expect(sineSNR(before, t0: 0.5 + 0.2, fit: fit) > 30)
            #expect(window(pcm, origin: 0, from: hole.start.seconds, to: hole.end.seconds).allSatisfy { $0 == 0 })
            let afterStart = hole.end.seconds + 0.001
            let after = window(pcm, origin: 0, from: afterStart, to: 2.4)
            let kept = sineSNR(after, t0: 0.5 + afterStart - Sample.editGap, fit: fit)
            let swallowed = sineSNR(after, t0: 0.5 + afterStart, fit: fit)
            #expect(kept > 30, "跨过空洞后相位不对：\(kept) dB")
            #expect(swallowed < 10)
        }

        /// 登记的时长比原片实际读出来的长时，内核放行的出点照样可能超过原片：组装报错，不拼短一截的画面。
        @Test func clipPastSourceEndFails() async throws {
            let edit = try await Sample.edit.url()
            var reg = try await MediaProbe.importAsset(id: "e", path: edit.path)
            let real = reg.asset.media.duration
            reg.asset.media.duration = real + ticks(4)
            let engine = try Engine.open(try Env.scratch("doc").appendingPathComponent("project.db").path)
            _ = try await engine.perform(reg, actor: "media-tests")
            let clip = Clip(id: "a", asset: "e", sourceIn: real - ticks(1), sourceOut: real + ticks(2), start: 0)
            _ = try await engine.perform(InsertClip(track: "v1", clip: clip), actor: "media-tests")
            let doc = await engine.document()
            await engine.close()
            await #expect(throws: MediaError.self) { try await CompositionBuilder().build(doc) }
        }

        /// 登记过的素材挪了位置：路径不在了，按书签找回。
        @Test func movedAssetIsFoundByBookmark() async throws {
            let dir = try Env.scratch("moved")
            defer { try? FileManager.default.removeItem(at: dir) }
            let original = dir.appendingPathComponent("原片.mov"), moved = dir.appendingPathComponent("挪过.mov")
            try FileManager.default.copyItem(at: try await Sample.rotated.url(), to: original)
            let doc = try await document([("v1", "a", "r", 0, 1, 0)], assets: ["r": original])
            try FileManager.default.moveItem(at: original, to: moved)
            let tl = try await CompositionBuilder().build(doc)
            #expect(tl.duration == second && tl.segments.map(\.asset) == ["r"])
            let track = try #require(try await tl.composition.loadTracks(withMediaType: .video).first)
            #expect(try await track.load(.segments).count == 1)
        }

        /// 登记的路径上的文件只是修改时间变了（内容没变）照样用；换成别的文件就报找不回，不拿错的去拼。
        @Test func changedAssetIsRefused() async throws {
            let dir = try Env.scratch("changed")
            defer { try? FileManager.default.removeItem(at: dir) }
            let path = dir.appendingPathComponent("原片.mov")
            try FileManager.default.copyItem(at: try await Sample.rotated.url(), to: path)
            let doc = try await document([("v1", "a", "r", 0, 1, 0)], assets: ["r": path])
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 60)], ofItemAtPath: path.path)
            #expect(try await CompositionBuilder().build(doc).segments.count == 1)
            try FileManager.default.removeItem(at: path)
            try FileManager.default.copyItem(at: try await Sample.hlg.url(), to: path)   // 同名换了个 1 秒的片子
            let error = await #expect(throws: MediaError.self) { try await CompositionBuilder().build(doc) }
            #expect(error.map { "\($0)".contains("找不回") } == true, "\(String(describing: error))")
        }

        @Test func emptyDocumentIsEmptyComposition() async throws {
            let tl = try await CompositionBuilder().build(Document())
            #expect(tl.duration == 0 && tl.segments.isEmpty && tl.audioMix == nil)
        }
    }
}
