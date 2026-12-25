// 渲染缓存和转场窗口：窗口的边切段，窗口里的段不进缓存（导出当场整条合成渲）；分段失效用内核每次提交发的窗口
// （EngineChange.windows），紧挨着转场波纹删一刀照样只重算常数段；变更流并过的几步按并过的 range 失效，结果一样对；
// 窗口挪了，出了窗口的段后台补渲、进了窗口的段不再从缓存拿，导出时窗口那一截和不带缓存整条渲的对得上。
import AVFoundation
import Foundation
import Kernel
@testable import Media
import Testing

extension MediaTests {
    @Suite(.serialized) struct WindowCacheTests {
        /// 一条轨道 `count` 个首尾相接的 2 秒片段，第二个起开头挂 0.5 秒叠化。
        static func bulk(_ count: Int) throws -> Document {
            var doc = Document()
            try Diff(addedAssets: [SegmentPlanTests.asset("a")], addedTrack: "v1").apply(to: &doc)
            let len = ticks(2)
            try Diff(added: (0..<count).map { i in
                Placed(track: "v1", clip: Clip(id: "c\(i)", asset: "a", sourceIn: Ticks(i % 100 + 1) * len, sourceOut: Ticks(i % 100 + 2) * len,
                                               start: Ticks(i) * len,
                                               transition: i == 0 ? nil : Transition(kind: .dissolve, duration: ticks(0.5))))
            }).apply(to: &doc)
            return doc
        }

        /// 套上命令，连同内核这次提交会发出去的转场窗口交给分段，返回重算了几段。
        static func step(_ command: some EditCommand, _ doc: inout Document, _ plan: inout SegmentPlan) throws -> Int {
            let diff = try command.apply(to: &doc)
            plan.update([.init(diff: diff, reach: .windows(try doc.transitionReach(after: diff)))], in: doc)
            return plan.recomputed
        }

        /// 每个切点都有转场：波纹删掉一个片段（后一片接上来，窗口跟着挪）、波纹删一段跨在窗口上、波纹裁一刀、改一个
        /// 转场的种类和时长，1 万片段和 100 片段重算的段数一样，结果和整条重切一样。
        @Test func rippleNextToATransitionRecomputesAConstantNumber() throws {
            var counts: [[Int]] = []
            for n in [100, 10_000] {
                var doc = try Self.bulk(n), plan = SegmentPlan(doc)
                #expect(plan.segments.filter(\.blended).count == 2 * (n - 1))   // 每个窗口被切点分成两段
                let k = n / 3, cut = try #require(doc.clip("c\(k)")).clip.start
                var c: [Int] = []
                c.append(try Self.step(DeleteClip(clip: "c\(k)", ripple: true), &doc, &plan))
                c.append(try Self.step(RippleDelete(start: cut - ticks(0.1), end: cut + ticks(0.3), newID: "r"), &doc, &plan))
                c.append(try Self.step(TrimClip(clip: "c\(n / 2)", edge: .inPoint, by: ticks(0.2), ripple: true), &doc, &plan))
                c.append(try Self.step(SetTransition(clip: "c\(n / 2 + 1)", kind: .wipeLeft, duration: ticks(1)), &doc, &plan))
                #expect(plan.segments == SegmentPlan(doc).segments && plan.fullRebuilds == 0)
                print("转场分段：\(n) 片段，四次改动各重算 \(c) 段")
                counts.append(c)
            }
            #expect(counts[0] == counts[1], "\(counts)")
            #expect(counts[0].allSatisfy { $0 <= 18 }, "\(counts)")
        }

        /// 两条视频轨，片段有长有短；随机改 300 步（加片段、设转场、删、裁、挪、波纹删、撤销），每一步连同内核会发的窗口
        /// 交给分段（有时攒几步一起），增量结果和整条重切一样，没走兜底；确实切出过窗口里的段。三个种子。
        @Test(arguments: [20261211, 5, 77] as [UInt64]) func incrementalMatchesFullPassWithTransitions(seed: UInt64) throws {
            var rng = SplitMix(seed: seed)
            var doc = Document()
            try Diff(addedAssets: [SegmentPlanTests.asset("a")], addedTrack: "v1").apply(to: &doc)
            try Diff(addedTrack: "v2").apply(to: &doc)
            var plan = SegmentPlan(doc)
            var pending: [SegmentPlan.Commit] = [], history: [Diff] = []
            var sawBlended = false
            for step in 0..<300 {
                let clips = doc.tracks.flatMap { t in t.clips.map { (t.id, $0) } }
                let pick = clips.isEmpty ? nil : clips[rng.next(clips.count)]
                let t = ticks(Double(rng.next(160)) / 4)
                let kinds = Transition.Kind.allCases
                let command: (any EditCommand)?
                switch rng.next(9) {
                case 0, 1:
                    let from = ticks(Double(1 + rng.next(100)))
                    command = InsertClip(track: ["v1", "v2"][rng.next(2)], clip: Clip(
                        id: "n\(step)", asset: "a", sourceIn: from, sourceOut: from + ticks([1, 3, 12][rng.next(3)]), start: t))
                case 2, 3: command = pick.map { SetTransition(clip: $0.1.id, kind: rng.next(5) == 0 ? nil : kinds[rng.next(kinds.count)],
                                                              duration: ticks(Double(1 + rng.next(8)) / 4)) }
                case 4: command = pick.map { DeleteClip(clip: $0.1.id, ripple: rng.next(2) == 0) }
                case 5: command = pick.map { TrimClip(clip: $0.1.id, edge: rng.next(2) == 0 ? .inPoint : .outPoint,
                                                      by: ticks(Double(rng.next(9)) / 4 - 1), ripple: rng.next(2) == 0) }
                case 6: command = pick.map { MoveClip(clip: $0.1.id, track: $0.0, start: t) }
                case 7: command = RippleDelete(start: t, end: t + ticks(0.75), tracks: rng.next(2) == 0 ? [] : ["v1"], newID: "n\(step)")
                default: command = nil   // 撤销
                }
                let diff: Diff
                if let command {
                    guard let d = try? command.apply(to: &doc) else { continue }
                    diff = d
                    history.append(d)
                } else {
                    guard let last = history.popLast() else { continue }
                    diff = last.inverted()
                    try diff.apply(to: &doc)
                }
                pending.append(.init(diff: diff, reach: .windows(try doc.transitionReach(after: diff))))
                if rng.next(3) != 0 || step == 299 {
                    plan.update(pending, in: doc)
                    pending = []
                    let full = SegmentPlan(doc).segments
                    #expect(plan.segments == full, "第 \(step) 步")
                    if plan.segments != full { break }
                    sawBlended = sawBlended || full.contains(where: \.blended)
                }
            }
            #expect(plan.fullRebuilds == 0 && sawBlended)
        }

        /// 配方：转场不进配方（加、改转场，窗口外的段键不变）；套了 LUT 的段配方里有 LUT 文件的身份，LUT 换了文件
        /// （relink）配方变，用它的段增量重算，和整条重切一样。
        @Test func recipesFollowTheLUTNotTheTransition() throws {
            var doc = try Self.bulk(3)   // 窗口 [1.75, 2.25)、[3.75, 4.25)
            let lut = Asset(id: "l", path: "/不存在/l.cube", bookmark: Data(), size: 10, modified: 0, fingerprint: "1111",
                            media: MediaInfo(duration: 0, width: 0, height: 0, frameDuration: 0, variableFrameRate: false, codec: "cube",
                                             bitDepth: 0, transfer: "", primaries: "", matrix: "", rotation: 0, hasAudio: false, lut: 2))
            try Diff(addedAssets: [lut]).apply(to: &doc)
            // c1 [2, 4) 在两个窗口之间的那截。
            func outside() -> String { SegmentPlan.recipeText(in: doc, from: ticks(2.5), to: ticks(3.5)) }
            let plain = outside()
            _ = try SetTransition(clip: "c1", kind: .wipeLeft, duration: ticks(1)).apply(to: &doc)   // 窗口 [1.5, 2.5)
            #expect(outside() == plain)
            _ = try SetLUT(clips: ["c1"], lut: "l").apply(to: &doc)
            let graded = outside()
            #expect(graded != plain && graded.contains("1111"))
            var plan = SegmentPlan(doc)
            var moved = lut
            moved.fingerprint = "2222"
            let relink = Diff(relinked: [Relink(old: lut, new: moved)])
            try relink.apply(to: &doc)
            plan.update(relink, in: doc)
            #expect(outside() != graded && plan.segments == SegmentPlan(doc).segments)
        }

        /// 窗口伸缩越过另一条轨道上的切点：只按差异标脏、扩到左右邻段和最近的片段起止，会漏掉窗口新伸进去（或退出来）
        /// 的那一截（另一条轨道上 3.25、3.5 秒的切点挡住了往外扩）。变长要并上改后窗口（漏 3–3.5 秒），变短要并上改前
        /// 窗口（漏 3–3.25 秒）。
        @Test func windowsReachPastAnotherTracksEdge() throws {
            var doc = Document()
            try Diff(addedAssets: [SegmentPlanTests.asset("a")], addedTrack: "v1").apply(to: &doc)
            try Diff(addedTrack: "v2").apply(to: &doc)
            func clip(_ id: String, _ from: Double, _ to: Double) -> Clip {
                Clip(id: id, asset: "a", sourceIn: ticks(10 + from), sourceOut: ticks(10 + to), start: ticks(from))
            }
            try Diff(added: [Placed(track: "v1", clip: clip("a", 0, 4)), Placed(track: "v1", clip: clip("b", 4, 8)),
                             Placed(track: "v2", clip: clip("x", 0, 3.25)), Placed(track: "v2", clip: clip("z", 3.25, 3.5)),
                             Placed(track: "v2", clip: clip("y", 3.5, 8))]).apply(to: &doc)
            var plan = SegmentPlan(doc)
            for d in [0.4, 2, 0.4] {   // 窗口 [3.8, 4.2) → [3, 5) → [3.8, 4.2)
                _ = try Self.step(SetTransition(clip: "b", kind: .dissolve, duration: ticks(d)), &doc, &plan)
                #expect(plan.segments == SegmentPlan(doc).segments && plan.fullRebuilds == 0, "\(d) 秒")
            }
        }

        /// 订阅了变更流却没来得及取：两步（转场变长、越过另一条轨道 1.7 秒的切点；波纹裁短）并成一条，没有窗口。按日志里
        /// 的两步差异、并过的 range 失效，结果和整条重切一样（只按差异会漏掉窗口新伸进去的 1.2–1.7 秒）。
        @Test func mergedChangesFallBackToTheirRange() async throws {
            let dir = try Env.scratch("window-merged")
            defer { try? FileManager.default.removeItem(at: dir) }
            let engine = try Engine.open(dir.appendingPathComponent("project.db").path)
            _ = try await engine.perform(try await MediaProbe.importAsset(id: "e", path: try await Sample.edit.url().path), actor: "media-tests")
            for (track, id, from, to, at) in [("v1", "c0", 1.0, 3.0, 0.0), ("v1", "c1", 1.0, 3.0, 2.0),
                                              ("v2", "x", 0.0, 1.7, 0.0), ("v2", "y", 2.0, 4.3, 1.7)] {
                let clip = Clip(id: id, asset: "e", sourceIn: ticks(from), sourceOut: ticks(to), start: ticks(at),
                                transition: id == "c1" ? Transition(kind: .dissolve, duration: ticks(0.4)) : nil)
                _ = try await engine.perform(InsertClip(track: track, clip: clip), actor: "media-tests")
            }
            var plan = SegmentPlan(await engine.document())
            let seen = await engine.lastSeq
            let changes = engine.changes()
            _ = try await engine.perform(SetTransition(clip: "c1", kind: .wipeUp, duration: ticks(1.6)), actor: "media-tests")
            _ = try await engine.perform(TrimClip(clip: "c1", edge: .outPoint, by: ticks(-0.3), ripple: true), actor: "media-tests")
            var it = changes.makeAsyncIterator()
            let change = try #require(await it.next())
            try #require(change.first == seen + 1 && change.seq == seen + 2 && change.windows == nil)
            let commits = try await engine.entries(after: seen, limit: 2).map { e in
                SegmentPlan.Commit(diff: try JSONDecoder().decode(Diff.self, from: Data(e.diff.utf8)),
                                   reach: e.seq == change.seq ? .range(change.range) : .merged)
            }
            let doc = await engine.document()
            plan.update(commits, in: doc)
            #expect(plan.segments == SegmentPlan(doc).segments && plan.fullRebuilds == 0)
            await engine.close()
        }

        /// 两个 1.5 秒片段（前一个套 LUT，声音轨在 1.2 秒有个切点），切点 1.5 秒，后一个挂叠化，时长 0.4 → 0.8（渲染器开着时改，按变更带的窗口增量更新）→ 0.2 秒
        /// （停着时改，重新开始后整条重来）。每次后台渲完：窗口里的段没有缓存文件、不算在要渲的段里，别的都渲好（0.8 时
        /// 新进窗口的 1.1–1.3 秒不再从缓存拿；0.2 时出了窗口的 1.1–1.4 秒补渲了）；带缓存导出只重编窗口那几帧，窗口里和
        /// 窗口外的帧都和不带缓存整条渲的对得上（两次编码的关键帧位置不同，比不了逐字节；窗口外的段单独渲时去掉了转场，
        /// 段头不会变成淡入）。
        @Test func windowSegmentsStayOutOfTheCache() async throws {
            let dir = try Env.scratch("window-cache")
            defer { try? FileManager.default.removeItem(at: dir) }
            let engine = try Engine.open(dir.appendingPathComponent("project.db").path, options: StoreOptions(foreground: ForegroundActivity()))
            _ = try await engine.perform(try await MediaProbe.importAsset(id: "e", path: try await Sample.edit.url().path), actor: "media-tests")
            let lut = dir.appendingPathComponent("invert.cube")
            try Data(LUTTests.invert.utf8).write(to: lut)
            _ = try await engine.perform(try await MediaProbe.importAsset(id: "l", path: lut.path), actor: "media-tests")
            for (id, from, at) in [("a", 0.5, 0.0), ("b", 3.0, 1.5)] {   // 前一片套反相 LUT，缓存里的段也要套上
                let clip = Clip(id: id, asset: "e", sourceIn: ticks(from), sourceOut: ticks(from + 1.5), start: ticks(at),
                                grade: id == "a" ? Grade(lut: "l", amount: 700) : nil)
                _ = try await engine.perform(InsertClip(track: "v1", clip: clip), actor: "media-tests")
            }
            // 声音轨上 1.2 秒有个切点：窗口变到 0.8 秒时往前伸过它，只按差异标脏会漏掉 1.1–1.2 秒。
            _ = try await engine.perform(try await MediaProbe.importAsset(id: "t", path: try await Sample.tone.url().path), actor: "media-tests")
            for (id, from, to) in [("s1", 0.0, 1.2), ("s2", 1.2, 3.0)] {
                let clip = Clip(id: id, asset: "t", sourceIn: ticks(from), sourceOut: ticks(to), start: ticks(from))
                _ = try await engine.perform(InsertClip(track: "a1", clip: clip), actor: "media-tests")
            }
            let options = ExportOptions(mode: .transcode)
            let cache = try RenderCache(projectDirectory: dir)
            let renderer = SegmentRenderer(engine: engine, cache: cache, options: options)
            for d in [0.4, 0.8, 0.2] {
                if d == 0.2 { await renderer.stop() }
                _ = try await engine.perform(SetTransition(clip: "b", kind: .dissolve, duration: ticks(d)), actor: "media-tests")
                await renderer.start()
                let window = ticks(1.5 - d / 2)..<ticks(1.5 + d / 2)
                await expectSoon(renderer, 40) {
                    let s = await renderer.current()
                    let live = await renderer.segmentFiles().map(\.segment).filter(\.blended)
                    return live.map(\.start).min() == window.lowerBound && live.map(\.end).max() == window.upperBound
                        && s.segments > 0 && s.cached == s.segments
                }
                let doc = await engine.document()
                let files = await renderer.segmentFiles(), full = SegmentPlan(doc).segments
                #expect(files.allSatisfy { full.contains($0.segment) })
                for f in files {
                    let inside = window.overlaps(f.segment.start..<f.segment.end)
                    #expect(f.segment.blended == inside && (f.file == nil) == inside, "\(d)：\(f.segment.start)–\(f.segment.end)")
                }
                let status = await renderer.current()
                #expect(status.live == files.filter(\.segment.blended).count)
                if d == 0.4 {   // 刚开始渲：只渲了窗口外的段，缓存里也只有它们
                    #expect(status.rendered == status.segments && cache.entries().count == status.segments, "\(status)")
                }
                let whole = dir.appendingPathComponent("whole-\(d).mov"), stitched = dir.appendingPathComponent("cached-\(d).mov")
                let reference = try await Exporter().export(doc, to: whole, options: options)
                let r = try await Exporter().export(doc, to: stitched, options: options, cache: cache)
                #expect(r.videoFrames == reference.videoFrames && r.reencodedFrames == Int((d * 30).rounded()),
                        "\(d)：\(r.videoFrames) 帧，重编 \(r.reencodedFrames)")
                let size = CGSize(width: 640, height: 360)
                for at in [0.2, 1.5 - d / 2 - 0.02, 1.5 - d / 2 + 0.02, 1.5, 1.5 + d / 2 - 0.02, 1.5 + d / 2 + 0.02, 2.8] {
                    let p = psnr(try await grayFrame(stitched, at: at, size: size), try await grayFrame(whole, at: at, size: size))
                    #expect(p >= 32, "\(d)：\(at) 秒亮度 PSNR \(p) dB")
                }
            }
            await renderer.stop()
            await engine.close()
        }
    }
}
