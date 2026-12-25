// 渲染缓存：目录不进备份、残留的半截文件打开就清、回收按最久没用的先删、空闲低于下限不写；
// 后台渲染器按段渲进缓存，前台占用时不开工、渲到一半被占用就停下删掉半截，空间不够停下等触发，改一刀只重算几段；
// 导出拼段（命中、没命中、命中挨着）：段起点正好是 IDR、段尾正好结束，ffmpeg 逐帧校验干净，接缝两边和整条重编码对得上；
// 缓存坏了当没命中，全命中时一帧不重编。用外盘 8 秒 4K 样片（只读）和本次运行临时目录。
import AVFoundation
import CoreGraphics
import Foundation
import Kernel
@testable import Media
import Testing

extension MediaTests {
    @Suite(.serialized) struct RenderCacheTests {
        /// 和 ExportTests.fourKPieces 同一种切法：三段首尾相接，切点都不在关键帧上。
        static let pieces = [(0.37, 2.6), (3.41, 5.2), (6.23, 7.5)]

        /// 开着的工程：源片 `source` 按 `pieces` 首尾相接放在 v1。
        func project(_ dir: URL, source: URL = Sample.fourK, pieces: [(Double, Double)] = pieces) async throws -> Engine {
            let engine = try Engine.open(dir.appendingPathComponent("project.db").path,
                                         options: StoreOptions(foreground: ForegroundActivity()))
            _ = try await engine.perform(try await MediaProbe.importAsset(id: "k", path: source.path), actor: "media-tests")
            var at = 0.0
            for (i, p) in pieces.enumerated() {
                let clip = Clip(id: "c\(i)", asset: "k", sourceIn: ticks(p.0), sourceOut: ticks(p.1), start: ticks(at))
                _ = try await engine.perform(InsertClip(track: "v1", clip: clip), actor: "media-tests")
                at += p.1 - p.0
            }
            return engine
        }

        /// 后台把当前方案的段全渲完（最多等 `seconds` 秒）。
        func fill(_ renderer: SegmentRenderer, seconds: Double = 40) async throws {
            await expectSoon(renderer, seconds) {
                let s = await renderer.current()
                return s.segments > 0 && s.cached == s.segments
            }
        }

        @Test func cacheDirectoryHousekeeping() throws {
            let dir = try Env.scratch("render-cache")
            defer { try? FileManager.default.removeItem(at: dir) }
            let shard = dir.appendingPathComponent("render-cache/ab", isDirectory: true)
            try FileManager.default.createDirectory(at: shard, withIntermediateDirectories: true)
            try Data(count: 10).write(to: shard.appendingPathComponent("abc.partial"))
            let free = Box(Int64(50) << 30)
            let cache = try RenderCache(projectDirectory: dir, limit: 3000, floor: Int64(10) << 30) { free.value }
            let excluded = try cache.directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
            #expect(excluded == true)
            #expect(try FileManager.default.contentsOfDirectory(atPath: shard.path).isEmpty)   // 半截文件清了
            for (i, key) in ["ab01", "ab02", "ab03", "ab04"].enumerated() {
                let url = cache.url(for: key)
                try Data(count: 1000).write(to: url)
                try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(1000 + i))],
                                                      ofItemAtPath: url.path)
            }
            #expect(cache.entries().map(\.key) == ["ab01", "ab02", "ab03", "ab04"])
            // 4000 字节超了 3000 的上限：回收最久没用的一段。
            #expect(cache.reserve().dropped == 1)
            #expect(cache.entries().map(\.key) == ["ab02", "ab03", "ab04"])
            // 空闲低于下限：一段一段回收直到够（每段 1000 字节），删光还不够就不写。
            free.value = (Int64(10) << 30) - 1500
            let r = cache.reserve()
            #expect(r.refused == nil && r.dropped == 2 && cache.entries().map(\.key) == ["ab04"])
            free.value = Int64(1) << 30
            let refused = cache.reserve()
            #expect(refused.refused?.contains("下限") == true && cache.entries().isEmpty)
            // 当前时间线的段不回收：超了上限，只删别的；只剩当前的还超就不写。
            free.value = Int64(50) << 30
            for key in ["ab05", "ab06", "ab07", "ab08"] { try Data(count: 1000).write(to: cache.url(for: key)) }
            let current: Set = ["ab05", "ab06", "ab07"]
            #expect(cache.reserve(keeping: current).dropped == 1 && Set(cache.entries().map(\.key)) == current)
            try Data(count: 1000).write(to: cache.url(for: "ab09"))
            let full = cache.reserve(keeping: current.union(["ab09"]))
            #expect(full.dropped == 0 && full.refused?.contains("上限") == true && cache.entries().count == 4)
        }

        /// 命中、没命中、命中挨着拼；坏了的缓存当没命中；全命中一帧不重编。三种成片都和整条重编码对得上。
        @Test func stitchedExportMatchesWholeTranscode() async throws {
            let dir = try Env.scratch("render-stitch")
            defer { try? FileManager.default.removeItem(at: dir) }
            let engine = try await project(dir)
            let doc = await engine.document()
            let options = ExportOptions(mode: .transcode)
            let whole = dir.appendingPathComponent("whole.mov")
            let reference = try await Exporter().export(doc, to: whole, options: options)
            let cache = try RenderCache(projectDirectory: dir)
            let renderer = SegmentRenderer(engine: engine, cache: cache, options: options)
            await renderer.start()
            try await fill(renderer)
            await renderer.stop()
            let files = await renderer.segmentFiles()
            #expect(files.count == 3 && files.allSatisfy { $0.file != nil })
            let seams = files.dropFirst().map(\.segment.start)

            try FileManager.default.removeItem(at: try #require(files[1].file))   // 中间一段没了
            let mixed = dir.appendingPathComponent("mixed.mov")
            let m = try await Exporter().export(doc, to: mixed, options: options, cache: cache)
            #expect(m.videoFrames == reference.videoFrames && m.reencodedFrames > 0 && m.reencodedFrames < m.videoFrames)
            try await expectStitched(mixed, reference: whole, seams: seams, ffmpeg: true)

            let first = try #require(files[0].file)   // 第一段坏了（截掉一半）
            let handle = try FileHandle(forWritingTo: first)
            try handle.truncate(atOffset: try handle.seekToEnd() / 2)
            try handle.close()
            let broken = dir.appendingPathComponent("broken.mov")
            let b = try await Exporter().export(doc, to: broken, options: options, cache: cache)
            #expect(b.videoFrames == reference.videoFrames && b.reencodedFrames > m.reencodedFrames && b.reencodedFrames < b.videoFrames)
            #expect(!FileManager.default.fileExists(atPath: first.path))   // 坏的删了
            // 坏的第一段拷到它时才发现，单独当场渲；第二段本来就要渲。接缝在第二、三段头。
            try await expectStitched(broken, reference: whole, seams: seams, ffmpeg: false)

            await renderer.start()   // 后台补齐
            try await fill(renderer)
            await renderer.stop()
            let hit = dir.appendingPathComponent("hit.mov")
            let h = try await Exporter().export(doc, to: hit, options: options, cache: cache)
            #expect(h.videoFrames == reference.videoFrames && h.reencodedFrames == 0)
            try await expectStitched(hit, reference: whole, seams: seams, ffmpeg: true)
            await engine.close()
        }

        /// 零多帧：段的真起止挪到整条渲时出帧的地方。单轨直读的变帧素材（长片段内部的切点挪到源片下一帧，画面结束后只有
        /// 声音的空档里按声音切的切点挪到空档末尾）和走合成器的（多轨叠放加标题，挪到合成网格，空档里合成器也按网格出黑场）各一条：拼出来（命中、没命中挨着；全命中；
        /// 拷到才发现坏了的一段当场渲）的每一帧时间都和整条重编码一样，帧数相同、没有两帧同一时刻。缓存段一段一段开，
        /// 同一时刻最多开着一段，排方案时不开。段粒度调成 1.01 秒，6 秒的样片里就有好几个内部切点。
        @Test(arguments: [false, true]) func stitchedFramesMatchWholeTranscode(composed: Bool) async throws {
            let dir = try Env.scratch("render-frames")
            defer { try? FileManager.default.removeItem(at: dir) }
            let engine = try Engine.open(dir.appendingPathComponent("project.db").path,
                                         options: StoreOptions(foreground: ForegroundActivity()))
            _ = try await engine.perform(try await MediaProbe.importAsset(id: "e", path: try await Sample.edit.url().path),
                                         actor: "media-tests")
            // 只有声音的素材：画面结束后声音还响 2.1 秒，画面空档里有按声音切的切点（Codex 第四轮的例子）。
            let sine = dir.appendingPathComponent("sine.m4a")
            try await run(Env.ffmpeg, ["-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi",
                                       "-i", "sine=frequency=550:sample_rate=48000:duration=4", "-c:a", "aac", sine.path])
            _ = try await engine.perform(try await MediaProbe.importAsset(id: "s", path: sine.path), actor: "media-tests")
            var clips = [("v1", Clip(id: "a", asset: "e", sourceIn: ticks(0.2), sourceOut: ticks(2.9), start: 0)),
                         ("v1", Clip(id: "b", asset: "e", sourceIn: ticks(3.11), sourceOut: ticks(5.9), start: ticks(3.07))),  // 前面空 0.17 秒
                         ("a1", Clip(id: "s", asset: "s", sourceIn: 0, sourceOut: ticks(3.5), start: ticks(4.5)))]   // 到 8 秒
            if composed {   // 有标题、有第二条视频轨都走合成器
                clips.append(("t", title("t", "字", at: 1.234, length: 0.5)))
                _ = try await engine.perform(try await MediaProbe.importAsset(id: "r", path: try await Sample.rotated.url().path),
                                             actor: "media-tests")
                clips.append(("v2", Clip(id: "x", asset: "r", sourceIn: 0, sourceOut: ticks(1.5), start: ticks(0.71))))
            }
            for (track, clip) in clips { _ = try await engine.perform(InsertClip(track: track, clip: clip), actor: "media-tests") }
            let doc = await engine.document()
            let options = ExportOptions(mode: .transcode)
            let whole = dir.appendingPathComponent("whole.mov")
            _ = try await Exporter().export(doc, to: whole, options: options)
            let reference = try await framePTS(whole)
            if composed {   // 合成路线每个格点一帧：画布是第一条片段的大小，只有它一层时合成器直通原片，变帧那截也不缺格
                let grid = (0..<reference.count).map { CMTime(value: Int64($0) * 3000, timescale: 90_000) }
                #expect(reference == grid, "第一处不在格点上：\(zip(reference, grid).first { $0 != $1 }.map { "\($0.0.seconds) 对 \($0.1.seconds)" } ?? "帧数")")
            }
            let cache = try RenderCache(projectDirectory: dir, segmentLength: ticks(1.01))
            let renderer = SegmentRenderer(engine: engine, cache: cache, options: options)
            await renderer.start()
            try await fill(renderer)
            await renderer.stop()
            let files = await renderer.segmentFiles()
            #expect(files.count >= 8, "\(files.count) 段")   // 内部切点、空档（合成路线还有标题起止）都切开了
            try FileManager.default.removeItem(at: try #require(files[files.count / 2].file))
            for name in ["mixed", "hit", "broken"] {
                if name == "hit" {
                    await renderer.start()
                    try await fill(renderer)
                    await renderer.stop()
                }
                if name == "broken" {   // 截掉一半：文件还在，排方案时当命中，拷到它打开时才发现坏了
                    let handle = try FileHandle(forWritingTo: try #require(files[1].file))
                    try handle.truncate(atOffset: try handle.seekToEnd() / 2)
                    try handle.close()
                }
                let out = dir.appendingPathComponent("\(name).mov")
                let opened = cache.openedPieces.total
                let r = try await Exporter().export(doc, to: out, options: options, cache: cache)
                // 缓存段一段一段开：同一时刻最多开着一段；排方案时不开，每个在的文件只在拷它时开一次。
                #expect(cache.openedPieces.peak == 1 && cache.openedPieces.total - opened == files.count - (name == "mixed" ? 1 : 0),
                        "\(name)：最多同时开着 \(cache.openedPieces.peak) 段，开了 \(cache.openedPieces.total - opened) 次")
                let got = try await framePTS(out)
                let off = zip(got, reference).enumerated().first { abs(($0.1.0 - $0.1.1).seconds) > 1.5 / 90_000 }
                #expect(got.count == reference.count && off == nil,
                        "\(name)：拼的 \(got.count) 帧，整条 \(reference.count) 帧；第一处对不上 \(off.map { "第 \($0.0) 帧 \($0.1.0.seconds) 对 \($0.1.1.seconds)" } ?? "无")")
                #expect(zip(got, got.dropFirst()).allSatisfy { $0 < $1 }, "\(name)：有两帧同一时刻")
                #expect(name == "hit" ? r.reencodedFrames == 0 : r.reencodedFrames > 0 && r.reencodedFrames < r.videoFrames)
            }
            #expect(files[1].file.map { FileManager.default.fileExists(atPath: $0.path) } == false)   // 坏的删了
            await engine.close()
        }

        /// 键按段实际渲的区间算配方（Codex 的例子）：源片读不出帧表（参考影片，编辑表两段）时，片段中间的切点挪到片段末尾，
        /// 第一段实际渲整条片段。第一段名义区间外、实际区间里的东西改了，这一段的键也要变。以前拿片段中间的标题做例子，
        /// 有标题的时间线现在走合成器（切点在格点上，不再挪到片段末尾），改用另一条轨上不出画的片段（不透明度 0，
        /// 单轨直读不变）：挪了它，带缓存导出整条重渲，不拿旧段。
        @Test func keyCoversTheWholeRenderedInterval() async throws {
            let dir = try Env.scratch("render-interval")
            defer { try? FileManager.default.removeItem(at: dir) }
            let ref = dir.appendingPathComponent("ref.mov")
            try referenceMovie(try await Sample.edit.url(), pieces: [(0.2, 1.4), (1.6, 3.0)], to: ref)
            let engine = try Engine.open(dir.appendingPathComponent("project.db").path,
                                         options: StoreOptions(foreground: ForegroundActivity()))
            _ = try await engine.perform(try await MediaProbe.importAsset(id: "r", path: ref.path), actor: "media-tests")
            func hidden(_ from: Double) -> Clip {   // 只在第二个名义段 [1.01, 2.02) 里
                Clip(id: "t1", asset: "r", sourceIn: ticks(from), sourceOut: ticks(from + 0.6), start: ticks(1.2),
                     transform: Transform(opacity: 0))
            }
            for (track, clip) in [("v1", Clip(id: "a", asset: "r", sourceIn: 0, sourceOut: ticks(2.6), start: 0)), ("t", hidden(0))] {
                _ = try await engine.perform(InsertClip(track: track, clip: clip), actor: "media-tests")
            }
            let options = ExportOptions(mode: .transcode)
            let cache = try RenderCache(projectDirectory: dir, segmentLength: ticks(1.01))
            let renderer = SegmentRenderer(engine: engine, cache: cache, options: options)
            await renderer.start()
            try await fill(renderer)
            #expect(await renderer.segmentFiles().count == 1)   // 读不出帧表：别的片段起止、1.01 秒切点都挪到片段末尾，整条一段
            await renderer.stop()

            _ = try await engine.perform(DeleteClip(clip: "t1", ripple: false), actor: "media-tests")
            _ = try await engine.perform(InsertClip(track: "t", clip: hidden(0.1)), actor: "media-tests")
            let out = dir.appendingPathComponent("cached.mov")
            let r = try await Exporter().export(await engine.document(), to: out, options: options, cache: cache)
            #expect(r.reencodedFrames == r.videoFrames)   // 旧段的键对不上，整条当场渲
            await engine.close()
        }

        /// 源片开头有空编辑、入点早于第一帧（Codex 第五轮的例子）：第一帧拉到片段起点，另一条轨上不出画的片段（不透明度 0，
        /// 单轨直读不变；以前用标题，有标题现在走合成器）起点落在它里面。全命中拼出来的每一帧时间和整条重编码一样。
        @Test func firstFrameOverALeadingEmptyEdit() async throws {
            let dir = try Env.scratch("render-lead")
            defer { try? FileManager.default.removeItem(at: dir) }
            let ref = dir.appendingPathComponent("lead.mov")
            try referenceMovie(try await Sample.edit.url(), leadingGap: 0.05, pieces: [(0, 1.2)], to: ref)
            let engine = try Engine.open(dir.appendingPathComponent("project.db").path,
                                         options: StoreOptions(foreground: ForegroundActivity()))
            _ = try await engine.perform(try await MediaProbe.importAsset(id: "l", path: ref.path), actor: "media-tests")
            for (track, clip) in [("v1", Clip(id: "a", asset: "l", sourceIn: 0, sourceOut: ticks(1.25), start: 0)),
                                  ("t", Clip(id: "t", asset: "l", sourceIn: 0, sourceOut: ticks(0.5), start: ticks(0.02),
                                             transform: Transform(opacity: 0)))] {
                _ = try await engine.perform(InsertClip(track: track, clip: clip), actor: "media-tests")
            }
            let doc = await engine.document()
            let options = ExportOptions(mode: .transcode)
            let whole = dir.appendingPathComponent("whole.mov"), hit = dir.appendingPathComponent("hit.mov")
            _ = try await Exporter().export(doc, to: whole, options: options)
            let cache = try RenderCache(projectDirectory: dir, segmentLength: ticks(0.31))
            let renderer = SegmentRenderer(engine: engine, cache: cache, options: options)
            await renderer.start()
            try await fill(renderer)
            await renderer.stop()
            let r = try await Exporter().export(doc, to: hit, options: options, cache: cache)
            let (got, reference) = (try await framePTS(hit), try await framePTS(whole))
            #expect(r.reencodedFrames == 0 && got.count == reference.count, "拼的 \(got.count) 帧，整条 \(reference.count) 帧")
            #expect(zip(got, reference).allSatisfy { abs(($0 - $1).seconds) <= 1.5 / 90_000 }, "\(got.prefix(4).map(\.seconds))")
            await engine.close()
        }

        /// 走合成器的时间线中间有一截哪条轨都没有片段（Codex 的例子：缩放过的片段在 0–1 秒，另一条在 3–4 秒）：
        /// 这一截的段截出来是空文档，照样按段长出合成器的黑场。全命中拼出来和整条重编码帧数、时间都一样。
        @Test func emptyStretchOnTheCanvasIsRendered() async throws {
            let dir = try Env.scratch("render-empty")
            defer { try? FileManager.default.removeItem(at: dir) }
            let engine = try Engine.open(dir.appendingPathComponent("project.db").path,
                                         options: StoreOptions(foreground: ForegroundActivity()))
            _ = try await engine.perform(try await MediaProbe.importAsset(id: "e", path: try await Sample.edit.url().path),
                                         actor: "media-tests")
            for clip in [Clip(id: "a", asset: "e", sourceIn: 0, sourceOut: ticks(1), start: 0, transform: Transform(scale: 800)),
                         Clip(id: "b", asset: "e", sourceIn: ticks(1), sourceOut: ticks(2), start: ticks(3))] {
                _ = try await engine.perform(InsertClip(track: "v1", clip: clip), actor: "media-tests")
            }
            let doc = await engine.document()
            let options = ExportOptions(mode: .transcode)
            let whole = dir.appendingPathComponent("whole.mov"), hit = dir.appendingPathComponent("hit.mov")
            _ = try await Exporter().export(doc, to: whole, options: options)
            let cache = try RenderCache(projectDirectory: dir)
            let renderer = SegmentRenderer(engine: engine, cache: cache, options: options)
            await renderer.start()
            try await fill(renderer)
            await renderer.stop()
            #expect(await renderer.segmentFiles().count == 3)   // 0–1、1–3（空的）、3–4
            let r = try await Exporter().export(doc, to: hit, options: options, cache: cache)
            let (got, reference) = (try await framePTS(hit), try await framePTS(whole))
            #expect(r.reencodedFrames == 0 && got == reference, "拼的 \(got.count) 帧，整条 \(reference.count) 帧")
            await engine.close()
        }

        /// 参考影片：开头空 `leadingGap` 秒，接着依次放源片的几截（不拷数据，编辑表一截一段）。
        func referenceMovie(_ url: URL, leadingGap: Double = 0, pieces: [(Double, Double)], to out: URL) throws {
            let source = AVMovie(url: url)
            let movie = try AVMutableMovie(settingsFrom: source)
            var at = CMTime.zero
            for (a, b) in pieces {
                let r = CMTimeRange(start: CMTime(seconds: a, preferredTimescale: 600), end: CMTime(seconds: b, preferredTimescale: 600))
                try movie.insertTimeRange(r, of: source, at: at, copySampleData: false)
                at = at + r.duration
            }
            if leadingGap > 0 {
                movie.insertEmptyTimeRange(CMTimeRange(start: .zero, duration: CMTime(seconds: leadingGap, preferredTimescale: 600)))
            }
            try movie.writeHeader(to: out, fileType: .mov, options: .addMovieHeaderToDestination)
        }

        /// 成片各帧的显示时间，升序。
        func framePTS(_ url: URL) async throws -> [CMTime] {
            let track = try #require(try await AVURLAsset(url: url).loadTracks(withMediaType: .video).first)
            let cursor = try #require(track.makeSampleCursorAtFirstSampleInDecodeOrder())
            var out: [CMTime] = []
            repeat { out.append(cursor.presentationTimeStamp) } while cursor.stepInDecodeOrder(byCount: 1) == 1
            return out.sorted()
        }

        /// 接缝（缓存段、当场连续渲的一截，各自的头）处那一帧正好从接缝开始、是关键帧，前一帧正好在接缝结束；接缝前后各一帧和整条重编码比，亮度 PSNR ≥ 32 dB。
        func expectStitched(_ out: URL, reference: URL, seams: [Ticks], ffmpeg: Bool,
                            sourceLocation: SourceLocation = #_sourceLocation) async throws {
            if ffmpeg {
                let report = try await ffmpegCheck(out, source: Sample.fourK, pieces: Self.pieces)
                expectCleanJoins(report, exact: false, sourceLocation: sourceLocation)
                expectAudioInPlace(report.audio, sourceLocation: sourceLocation)
                try await expectPlayable(out, duration: 2.23 + 1.79 + 1.27, frames: report.expected_frames, sourceLocation: sourceLocation)
            }
            let track = try #require(try await AVURLAsset(url: out).loadTracks(withMediaType: .video).first)
            let size = CGSize(width: 960, height: 540)
            var worst = 99.0
            defer { print("拼段：\(out.lastPathComponent) 接缝两边和整条重编码比，亮度 PSNR 最低 \(String(format: "%.1f", worst)) dB") }
            for seam in seams {
                let t = MediaTime.cmTime(seam)
                let cursor = try #require(track.makeSampleCursor(presentationTimeStamp: t))
                #expect(abs((cursor.presentationTimeStamp - t).seconds) <= 1.5 / 90_000, "接缝 \(t.seconds) 秒的帧从 \(cursor.presentationTimeStamp.seconds) 开始",
                        sourceLocation: sourceLocation)
                #expect(cursor.currentSampleSyncInfo.sampleIsFullSync.boolValue, "接缝 \(t.seconds) 秒不是关键帧", sourceLocation: sourceLocation)
                #expect(cursor.stepInPresentationOrder(byCount: -1) == -1)
                let end = cursor.presentationTimeStamp + cursor.currentSampleDuration
                #expect(abs((end - t).seconds) <= 1.5 / 90_000, "接缝前一帧到 \(end.seconds) 结束", sourceLocation: sourceLocation)
                for at in [t.seconds - 0.03, t.seconds + 0.001] {
                    let p = psnr(try await grayFrame(out, at: at, size: size), try await grayFrame(reference, at: at, size: size))
                    worst = min(worst, p)
                    #expect(p >= 32, "\(at) 秒亮度 PSNR \(p) dB", sourceLocation: sourceLocation)
                }
            }
        }

        /// 前台占用时不开工；渲到一半被占用就停下、删掉半截，回到 0 接着渲完；改一刀只重算两段，新段接着渲；
        /// 空闲低于下限先回收旧段、还不够就停，放宽后 poke 接着渲。
        @Test func backgroundYieldsAndStops() async throws {
            let dir = try Env.scratch("render-bg")
            defer { try? FileManager.default.removeItem(at: dir) }
            let engine = try await project(dir, pieces: [(0.0, 7.5)])   // 一段 7.5 秒 4K，渲一段一秒上下
            let free = Box(Int64(50) << 30)
            let cache = try RenderCache(projectDirectory: dir) { free.value }
            let renderer = SegmentRenderer(engine: engine, cache: cache, options: .init(mode: .transcode))
            let playing = engine.foreground.begin("预览播放")
            await renderer.start()
            try await Task.sleep(for: .milliseconds(800))
            #expect(await renderer.current().rendered == 0)
            #expect(cache.entries().isEmpty)
            playing.release()
            #expect(await eventually(20) { !partials(cache).isEmpty })
            let scrubbing = engine.foreground.begin("拖动时间线")
            await expectSoon(renderer, 10) { await renderer.current().interrupted == 1 && partials(cache).isEmpty }
            #expect(cache.entries().isEmpty)
            #expect(await renderer.current().rendered == 0)
            scrubbing.release()
            await expectSoon(renderer, 30) { await renderer.current().rendered == 1 }

            _ = try await engine.perform(SplitClip(clip: "c0", at: ticks(3), newID: "c1"), actor: "media-tests")   // 变更流叫醒它
            await expectSoon(renderer, 30) {
                let s = await renderer.current()
                return s.segments == 2 && s.cached == 2
            }
            #expect(await renderer.current().recomputed == 2)

            free.value = Int64(5) << 30
            _ = try await engine.perform(SplitClip(clip: "c1", at: ticks(5), newID: "c2"), actor: "media-tests")
            await expectSoon(renderer, 10) { await renderer.current().stopped?.contains("下限") == true }
            // 先回收不在当前时间线上的（切开前的 3–7.5），还不够就不写；当前的 0–3 留着（回收了还得渲回来）。
            #expect(cache.entries().count == 1 && partials(cache).isEmpty)
            free.value = Int64(50) << 30
            await renderer.poke()   // 腾出空间：叫醒它
            await expectSoon(renderer, 40) {
                let s = await renderer.current()
                return s.segments == 3 && s.cached == 3 && s.stopped == nil
            }
            await renderer.stop()
            #expect(partials(cache).isEmpty)
            await engine.close()
        }

        /// 按导出设置渲：自动时时间线能纯剪切就不渲；片段摆过（缩放，要走合成器）就渲，摆回去又不用渲（和导出选路
        /// 同一处判断，Codex 的例子）；加了标题（要重编码）就渲。
        @Test func backgroundFollowsExportSettings() async throws {
            let dir = try Env.scratch("render-auto")
            defer { try? FileManager.default.removeItem(at: dir) }
            let engine = try await project(dir, source: try await Sample.edit.url(), pieces: [(0.5, 2.0), (2.5, 4.0)])
            let cache = try RenderCache(projectDirectory: dir)
            let renderer = SegmentRenderer(engine: engine, cache: cache)
            await renderer.start()
            await expectSoon(renderer, 10) { await renderer.current().stopped?.contains("不用渲") == true }
            #expect(cache.entries().isEmpty)
            _ = try await engine.perform(SetTransform(clip: "c0", scale: 800), actor: "media-tests")
            try await fill(renderer)
            #expect(await renderer.current().segments == 2 && !cache.entries().isEmpty)   // 0–1.5、1.5–3
            _ = try await engine.perform(SetTransform(clip: "c0", scale: 1000), actor: "media-tests")
            await expectSoon(renderer, 10) { await renderer.current().stopped?.contains("不用渲") == true }
            let title = Clip(id: "t0", asset: "", sourceIn: 0, sourceOut: ticks(1), start: ticks(1),
                             title: Title(text: "标题", size: 60), transform: Transform(x: 500, y: 800))
            _ = try await engine.perform(InsertClip(track: "t", clip: title), actor: "media-tests")
            try await fill(renderer)
            #expect(await renderer.current().segments == 4)   // 0–1、1–1.5、1.5–2、2–3
            await renderer.stop()

            // 上限比一段还小：渲完一段就停在「上限」，不回收它再渲（不会来回折腾）。
            let tight = try RenderCache(projectDirectory: dir.appendingPathComponent("tight", isDirectory: true), limit: 1)
            let small = SegmentRenderer(engine: engine, cache: tight, options: .init(mode: .transcode))
            await small.start()
            await expectSoon(small, 20) { await small.current().stopped?.contains("上限") == true }
            #expect(await small.current().rendered == 1 && tight.entries().count == 1)
            await small.stop()
            await engine.close()
        }
    }
}

/// 测试里改来改去的值。
final class Box<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var v: T
    init(_ v: T) { self.v = v }
    var value: T {
        get { lock.withLock { v } }
        set { lock.withLock { v = newValue } }
    }
}

/// `seconds` 秒内条件成立，不成立时报出渲染器的状态。
func expectSoon(_ renderer: SegmentRenderer, _ seconds: Double, sourceLocation: SourceLocation = #_sourceLocation,
                _ condition: () async -> Bool) async {
    let ok = await eventually(seconds, condition)
    let status = await renderer.current()
    #expect(ok, "\(status)", sourceLocation: sourceLocation)
}

/// 缓存目录里写了一半的文件。
func partials(_ cache: RenderCache) -> [String] {
    (FileManager.default.enumerator(atPath: cache.directory.path)?.allObjects as? [String] ?? []).filter { $0.hasSuffix(".partial") }
}

/// 每 50 毫秒看一次，`seconds` 秒内成立就返回真。
func eventually(_ seconds: Double, _ condition: () async -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(50))
    }
    return await condition()
}

/// 亮度 PSNR（dB）。
func psnr(_ a: [UInt8], _ b: [UInt8]) -> Double {
    var se = 0.0
    for i in a.indices {
        let d = Double(a[i]) - Double(b[i])
        se += d * d
    }
    let mse = se / Double(a.count)
    return mse == 0 ? 99 : 10 * log10(255 * 255 / mse)
}
