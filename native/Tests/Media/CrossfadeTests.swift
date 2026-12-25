// 转场的声音：交叉淡化的倍数照内核的转场窗口、等功率曲线；导出逐样本照它乘，窗口外和没有转场逐样本一样；预览的
// 处理插头和导出一样。
import AVFoundation
import Foundation
import Kernel
@testable import Media
import Testing

extension MediaTests {
    @Suite(.serialized) struct CrossfadeTests {
        static func asset(_ id: String, seconds: Double) -> Asset {
            Asset(id: id, path: "/不存在/\(id).wav", bookmark: Data(), size: 1000, modified: 0, fingerprint: "0123456789abcdef",
                  media: MediaInfo(duration: ticks(seconds), width: 0, height: 0, frameDuration: ticks(1.0 / 30),
                                   variableFrameRate: false, codec: "pcm", bitDepth: 16, transfer: "", primaries: "", matrix: "",
                                   rotation: 0, hasAudio: true))
        }

        static func clip(_ id: String, _ asset: String, _ from: Double, _ to: Double, at: Double, fade: Double? = nil,
                         volume: Int = 1000) -> Clip {
            Clip(id: id, asset: asset, sourceIn: ticks(from), sourceOut: ticks(to), start: ticks(at), volume: volume,
                 transition: fade.map { Transition(kind: .dissolve, duration: ticks($0)) })
        }

        /// a1：x、y 首尾相接，y 挂 1 秒转场（窗口 1.5–2.5 秒），空档后 z 挂 0.4 秒（前面没有紧挨的，从静音淡入）。
        /// a2：素材只有 4 秒，p 用到素材末尾、q 从素材开头起，内核标了两边停帧：声音不延长（只有一道），照样按窗口淡化；
        /// q 的音量是关键帧（整段 2000），淡化乘在关键帧的倍数上。
        @Test func gainsFollowTheEqualPowerCurve() throws {
            var q = Self.clip("q", "s", 0, 2, at: 2, fade: 1)
            q.keys[.volume] = [Keyframe(t: 0, v: 2000), Keyframe(t: ticks(2), v: 2000)]
            var doc = Document()
            try Diff(addedAssets: [Self.asset("l", seconds: 3600), Self.asset("s", seconds: 4)], addedTrack: "a1").apply(to: &doc)
            try Diff(addedTrack: "a2").apply(to: &doc)
            try Diff(added: [Placed(track: "a1", clip: Self.clip("x", "l", 10, 12, at: 0)),
                             Placed(track: "a1", clip: Self.clip("y", "l", 20, 22, at: 2, fade: 1)),
                             Placed(track: "a1", clip: Self.clip("z", "l", 30, 31, at: 5, fade: 0.4, volume: 500)),
                             Placed(track: "a2", clip: Self.clip("p", "s", 2, 4, at: 0)),
                             Placed(track: "a2", clip: q)]).apply(to: &doc)
            let lanes = Sounding.lanes(try #require(doc.track("a1")), in: doc)
            #expect(lanes.map { $0.map(\.clip.id) } == [["x", "z"], ["y"]])
            let all = Dictionary(uniqueKeysWithValues: lanes.joined().map { ($0.clip.id, $0) })
            let (x, y, z) = (all["x"]!, all["y"]!, all["z"]!)
            #expect(x.tail == ticks(0.5) && y.lead == ticks(0.5) && z.lead == 0 && x.fadeOut == ticks(1.5)..<ticks(2.5))
            #expect(y.tail == 0 && y.fadeOut == nil, "z 前面有空档，不从 y 淡出")
            let (gx, gy, gz) = (x.volume(rate: 48000), y.volume(rate: 48000), z.volume(rate: 48000))
            let mid = gx.gain(at: 96000) + gy.gain(at: 96000)
            #expect(abs(mid - Float(2).squareRoot()) < 1e-6 && gx.gain(at: 96000) == gy.gain(at: 96000), "窗口中点两片的倍数之和 \(mid)")
            for n in stride(from: Int64(72000), to: 120_000, by: 1200) {
                let power = gx.gain(at: n) * gx.gain(at: n) + gy.gain(at: n) * gy.gain(at: n)
                #expect(abs(power - 1) < 1e-6, "第 \(n) 个采样两片的平方和 \(power)")
            }
            #expect(gx.gain(at: 72000) == 1 && gy.gain(at: 72000) == 0 && gx.gain(at: 120_000) == 0 && gy.gain(at: 120_000) == 1)
            #expect(gx.gain(at: 71999) == 1 && gy.gain(at: 120_001) == 1, "窗口外原样")
            #expect(gz.gain(at: 239_999) == 0 && gz.gain(at: 240_000) == 0 && abs(gz.gain(at: 249_600) - 0.5 * Float(0.5).squareRoot()) < 1e-6
                    && gz.gain(at: 259_200) == 0.5, "淡入：\(gz.gain(at: 240_000)) \(gz.gain(at: 249_600)) \(gz.gain(at: 259_200))")
            let held = Sounding.lanes(try #require(doc.track("a2")), in: doc)
            #expect(held.count == 1 && held[0].allSatisfy { $0.lead == 0 && $0.tail == 0 })
            #expect(held[0].first?.fadeOut == ticks(1.5)..<ticks(2.5) && held[0].last?.fadeIn == ticks(1.5)..<ticks(2.5))
            let gq = try #require(held[0].last).volume(rate: 48000)
            #expect(abs(gq.gain(at: 96000) - Float(2).squareRoot()) < 1e-6 && gq.gain(at: 120_000) == 2, "\(gq.gain(at: 96000))")
        }

        /// 两个 WAV（解出来就是原样的采样）：a 是 tone 0.6–1.6 秒放在 0 秒，b 是 330 Hz 0.5–1.5 秒放在 1 秒、挂 0.4 秒
        /// 转场（窗口 0.8–1.2 秒）。导出交给写入端的 PCM 逐样本等于 cos·a + sin·b（a 延长到窗口尾、b 从窗口头起），
        /// 差不过 1e-6；导两次逐字节一样。预览分成两条合成音轨，经处理插头读出来和导出的逐样本对得上。
        @Test func windowFollowsTheCurveSampleBySample() async throws {
            let dir = try Env.scratch("crossfade")
            let wav = dir.appendingPathComponent("330.wav"), tone = try await Sample.tone.url()
            try VolumeTests.writeTone(to: wav, format: kAudioFormatLinearPCM, rate: 48000, channels: 1)
            let doc = try await document([], assets: ["t": tone, "w": wav],
                                         titles: [("a1", Self.clip("a", "t", 0.6, 1.6, at: 0)),
                                                  ("a1", Self.clip("b", "w", 0.5, 1.5, at: 1, fade: 0.4))])
            let bytes = try await VolumeTests.pcm(doc)
            #expect(bytes == (try await VolumeTests.pcm(doc)), "两次导出的 PCM 不一样")
            let out = VolumeTests.floats(bytes)
            let a = try await decodeAudio(AVURLAsset(url: tone), mix: nil, start: 0, end: 3)
            let b = try await decodeAudio(AVURLAsset(url: wav), mix: nil, start: 0, end: 2)
            try #require(out.count == 96000 && a.count >= 144_000 && b.count >= 96000)
            var worst = (diff: 0.0, at: 0)
            for i in 0..<96000 {
                let p = Double(i - 38400) / 19200
                let (ga, gb) = i < 38400 ? (1.0, 0.0) : i < 57600 ? (cos(.pi / 2 * p), sin(.pi / 2 * p)) : (0, 1)
                let want = ga * Double(i < 57600 ? a[28800 + i] : 0) + gb * Double(i >= 38400 ? b[i - 24000] : 0)
                if abs(Double(out[i]) - want) > worst.diff { worst = (abs(Double(out[i]) - want), i) }
            }
            #expect(worst.diff < 1e-6, "第 \(worst.at) 个采样和 cos·a + sin·b 差 \(worst.diff)")

            let tl = try await CompositionBuilder().build(doc)
            #expect(try await tl.composition.loadTracks(withMediaType: .audio).count == 2)
            let preview = try await decodeAudio(tl.composition, mix: tl.audioMix, start: 0, end: 2)
            try #require(preview.count >= 96000)
            let off = (0..<96000).map { abs(preview[$0] - out[$0]) }.max() ?? 1
            #expect(off < 1e-5, "预览和导出最大差 \(off)")
        }

        /// 两段 AAC 挂 0.4 秒转场，另一条轨上一段 WAV 盖住整段：窗口（0.8–1.2 秒）外的 PCM 和没加转场时逐样本一样，
        /// 窗口里不一样。AAC 是低码率的粉噪声（编码器会用 PNS，解出来的噪声跟从哪儿开解有关）：延长出来的那截要单独
        /// 开解，片段本身那截才和没加转场时一样。
        @Test func outsideTheWindowIsUnchanged() async throws {
            let noise = try Env.scratch("crossfade-noise").appendingPathComponent("noise.m4a")
            try await run(Env.ffmpeg, ["-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi",
                                       "-i", "anoisesrc=d=5:c=pink:r=48000:a=0.3:seed=7", "-c:a", "aac", "-b:a", "48k", noise.path])
            let assets = ["e": noise, "t": try await Sample.tone.url()]
            func pcm(fade: Double?) async throws -> [Float] {
                VolumeTests.floats(try await VolumeTests.pcm(try await document([], assets: assets, titles: [
                    ("v1", Self.clip("a", "e", 0.5, 1.5, at: 0)), ("v1", Self.clip("b", "e", 3, 4, at: 1, fade: fade)),
                    ("a2", Self.clip("c", "t", 0.5, 2.5, at: 0))])))
            }
            let plain = try await pcm(fade: nil), faded = try await pcm(fade: 0.4)
            try #require(plain.count == 96000 && faded.count == 96000)
            let outside = (0..<96000).filter { !(38400..<57600).contains($0) && plain[$0] != faded[$0] }
            #expect(outside.isEmpty, "窗口外有 \(outside.count) 个采样不一样，第一个在 \(outside.first ?? -1)")
            #expect((38400..<57600).contains { plain[$0] != faded[$0] }, "窗口里和没加转场一样")
        }
    }
}
