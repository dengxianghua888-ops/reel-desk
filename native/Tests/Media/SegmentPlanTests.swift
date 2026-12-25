// 渲染缓存的分段：改一刀只重算常数段（1 万片段和 100 片段一样多）；随机改动后增量结果和整条重切完全一样；
// 配方和位置、片段 id 无关，素材、入点、标题变了就变，带标题的段配方里有画法版本和 macOS 大版本。不碰媒体文件。
import CryptoKit
import Foundation
import Kernel
import Media
import Testing

extension MediaTests {
    @Suite struct SegmentPlanTests {
        static func asset(_ id: String, fingerprint: String = "0123456789abcdef") -> Asset {
            Asset(id: id, path: "/不存在/\(id).mov", bookmark: Data(), size: 1000, modified: 0, fingerprint: fingerprint,
                  media: MediaInfo(duration: ticks(3600), width: 1920, height: 1080, frameDuration: ticks(1.0 / 30),
                                   variableFrameRate: false, codec: "hvc1", bitDepth: 8, transfer: "", primaries: "", matrix: "",
                                   rotation: 0, hasAudio: true))
        }

        /// 一条轨道 `count` 个首尾相接的片段，每个 `seconds` 秒。
        static func bulk(_ count: Int, seconds: Double = 2) throws -> Document {
            var doc = Document()
            try Diff(addedAssets: [asset("a")], addedTrack: "v1").apply(to: &doc)
            let len = ticks(seconds)
            try Diff(added: (0..<count).map { i in
                Placed(track: "v1", clip: Clip(id: "c\(i)", asset: "a", sourceIn: Ticks(i % 100) * len,
                                               sourceOut: Ticks(i % 100 + 1) * len, start: Ticks(i) * len))
            }).apply(to: &doc)
            return doc
        }

        @Test func oneCutRecomputesAConstantNumberOfSegments() throws {
            var counts: [Int] = []
            for n in [100, 10_000] {
                var doc = try Self.bulk(n)
                var plan = SegmentPlan(doc)
                #expect(plan.segments.count == n && plan.recomputed == n)
                let mid = "c\(n / 2)"
                let at = try #require(doc.clip(mid)).clip.start + ticks(0.5)
                let started = DispatchTime.now().uptimeNanoseconds
                plan.update(try SplitClip(clip: mid, at: at, newID: "x").apply(to: &doc), in: doc)
                let ms = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6
                counts.append(plan.recomputed)
                plan.update(try DeleteClip(clip: "c\(n / 3)", ripple: true).apply(to: &doc), in: doc)
                counts.append(plan.recomputed)
                plan.update(try RippleDelete(start: ticks(3), end: ticks(4), newID: "r").apply(to: &doc), in: doc)
                counts.append(plan.recomputed)
                #expect(plan.segments == SegmentPlan(doc).segments && plan.fullRebuilds == 0)
                print("分段：\(n) 片段，切一刀更新 \(String(format: "%.2f", ms)) 毫秒，三次改动各重算 \(counts.suffix(3)) 段")
            }
            #expect(Array(counts.prefix(3)) == Array(counts.suffix(3)), "\(counts)")
            #expect(counts.allSatisfy { $0 <= 6 }, "\(counts)")
        }

        /// 三条轨道（两条画面、一条标题），片段有长有短（长的跨好几个 10 秒）；随机改 300 步，每步后（有时攒几步一起）
        /// 增量更新的结果和整条重切一模一样，也从没走兜底。三个种子。
        @Test(arguments: [20261210, 7, 99] as [UInt64]) func incrementalMatchesFullPass(seed: UInt64) throws {
            var rng = SplitMix(seed: seed)
            var doc = Document()
            try Diff(addedAssets: [Self.asset("a"), Self.asset("b", fingerprint: "fedcba9876543210")], addedTrack: "v1").apply(to: &doc)
            try Diff(addedTrack: "v2").apply(to: &doc)
            try Diff(addedTrack: "t").apply(to: &doc)
            var plan = SegmentPlan(doc)
            var pending: [Diff] = []
            var history: [Diff] = []
            var made = 0
            var sawLong = false, sawTitled = false
            for step in 0..<300 {
                let clips = doc.tracks.flatMap { t in t.clips.map { (t.id, $0) } }
                let pick = clips.isEmpty ? nil : clips[rng.next(clips.count)]
                let end = doc.tracks.map(\.end).max() ?? 0
                let t = ticks(Double(rng.next(400)) / 4)
                made += 1
                let command: (any EditCommand)?
                switch rng.next(10) {
                case 0, 1:
                    let track = ["v1", "v2"][rng.next(2)]
                    let len = ticks([0.5, 3, 12, 27][rng.next(4)])
                    let from = ticks(Double(rng.next(200)))
                    command = InsertClip(track: track, clip: Clip(id: "n\(made)", asset: ["a", "b"][rng.next(2)], sourceIn: from,
                                                                  sourceOut: from + len, start: t))
                case 2: command = AddText(track: "t", id: "n\(made)", start: t, end: t + ticks(Double(1 + rng.next(15))),
                                          title: Title(text: "字\(made)", size: 60), y: 800)
                case 3: command = pick.map { SplitClip(clip: $0.1.id, at: ($0.1.start + $0.1.end) / 2, newID: "n\(made)") }
                case 4: command = pick.map { DeleteClip(clip: $0.1.id, ripple: rng.next(2) == 0) }
                case 5: command = pick.map { TrimClip(clip: $0.1.id, edge: rng.next(2) == 0 ? .inPoint : .outPoint,
                                                      by: ticks(Double(rng.next(9)) - 4), ripple: rng.next(2) == 0) }
                case 6: command = pick.map { MoveClip(clip: $0.1.id, track: $0.0, start: t) }
                case 7: command = end > 0 ? RippleDelete(start: t % end, end: t % end + ticks(1.5),
                                                         tracks: rng.next(2) == 0 ? [] : ["v1"], newID: "n\(made)") : nil
                case 8: command = nil   // 撤销
                default: command = pick.map { TrimClip(clip: $0.1.id, edge: .outPoint, by: ticks(-0.25), ripple: true) }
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
                pending.append(diff)
                if rng.next(4) != 0 || step == 299 {
                    plan.update(pending.count == 1 ? pending[0] : Diff(group: pending), in: doc)
                    pending = []
                    let full = SegmentPlan(doc).segments
                    #expect(plan.segments == full, "第 \(step) 步")
                    if plan.segments != full { break }
                    sawLong = sawLong || full.contains { $0.length == SegmentPlan.maxLength }
                    sawTitled = sawTitled || full.contains(where: \.titled)
                }
            }
            #expect(plan.fullRebuilds == 0)
            #expect(sawLong && sawTitled)   // 随机改动确实走到了 10 秒切段和标题段
            // 切段时按「每层一个片段」算的配方，和对任一区间按文档算的配方（缓存键用它）是同一个算法。
            #expect(plan.segments.allSatisfy { $0.recipe == Self.sha(SegmentPlan.recipeText(in: doc, from: $0.start, to: $0.end)) })
        }

        static func sha(_ s: String) -> String { SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined() }

        /// 区间配方把和区间相交的片段、标题都算进去：一段视频 0–20 秒，标题 5–10 秒；[0, 20) 的配方随标题文字变，
        /// [0, 5) 的不变。
        @Test func intervalRecipeTakesEverythingInside() throws {
            var doc = Document()
            try Diff(addedAssets: [Self.asset("a")], addedTrack: "v1").apply(to: &doc)
            try Diff(added: [Placed(track: "v1", clip: Clip(id: "c", asset: "a", sourceIn: 0, sourceOut: ticks(20), start: 0))])
                .apply(to: &doc)
            _ = try AddText(track: "t", id: "title", start: ticks(5), end: ticks(10), title: Title(text: "旧字", size: 80)).apply(to: &doc)
            let whole = SegmentPlan.recipeText(in: doc, from: 0, to: ticks(20)), head = SegmentPlan.recipeText(in: doc, from: 0, to: ticks(5))
            _ = try DeleteClip(clip: "title", ripple: false).apply(to: &doc)
            _ = try AddText(track: "t", id: "title", start: ticks(5), end: ticks(10), title: Title(text: "新字", size: 80)).apply(to: &doc)
            #expect(SegmentPlan.recipeText(in: doc, from: 0, to: ticks(20)) != whole)
            #expect(SegmentPlan.recipeText(in: doc, from: 0, to: ticks(5)) == head)
        }

        /// 10 分钟的一个片段切成 60 段（源片时间每 10 秒一刀）；在 300.5 秒处分割、再裁掉开头 3 秒（波纹），
        /// 每次都只多出切点旁边的段，别的段配方不变（缓存照样命中）。
        @Test func splittingALongClipKeepsTheOtherSegments() throws {
            var doc = Document()
            try Diff(addedAssets: [Self.asset("a")], addedTrack: "v1").apply(to: &doc)
            try Diff(added: [Placed(track: "v1", clip: Clip(id: "c", asset: "a", sourceIn: 0, sourceOut: ticks(600), start: 0))])
                .apply(to: &doc)
            var plan = SegmentPlan(doc)
            #expect(plan.segments.count == 60)
            var before = Set(plan.segments.map(\.recipe))
            plan.update(try SplitClip(clip: "c", at: ticks(300.5), newID: "d").apply(to: &doc), in: doc)
            var fresh = plan.segments.filter { !before.contains($0.recipe) }
            #expect(plan.segments.count == 61 && fresh.map(\.start) == [ticks(300), ticks(300.5)])
            before = Set(plan.segments.map(\.recipe))
            plan.update(try TrimClip(clip: "c", edge: .inPoint, by: ticks(3), ripple: true).apply(to: &doc), in: doc)
            fresh = plan.segments.filter { !before.contains($0.recipe) }
            #expect(fresh.map(\.start) == [0], "\(fresh.map(\.start))")   // 开头那段变短，其余整体前移 3 秒、配方不变
            #expect(plan.segments == SegmentPlan(doc).segments)
        }

        /// 配方用排除法：片段和素材编码里的每个字段（嵌套的、关键帧数组里的也算）逐个改一下，不在排除清单里的配方都变，
        /// 在的（id、out、音量和音量关键帧、素材路径书签修改时间）都不变。片段带上全部效果字段（默认值不编码）；
        /// 以后加的字段只要编码里有值，这里自动逐个试到。
        @Test func recipeTakesEveryFieldButTheExclusions() throws {
            let asset = Self.asset("a")
            let region = Mask(shape: .rect, x: 300, y: 300, w: 200, h: 100)
            var clip = Clip(id: "c", asset: "a", sourceIn: ticks(2), sourceOut: ticks(12), start: ticks(1),
                            transform: Transform(x: 400, y: 600, scale: 1200, rotation: 50, opacity: 800), volume: 500,
                            mask: Mask(shape: .ellipse, x: 500, y: 500, w: 800, h: 600, rotation: 30, feather: 20, inverted: false),
                            blur: Blur(amount: 10, region: region))
            clip.keys[.x] = [Keyframe(t: ticks(2), v: 100), Keyframe(t: ticks(6), v: 900, curve: .ease)]
            clip.keys[.volume] = [Keyframe(t: ticks(3), v: 0)]
            let card = Clip(id: "t", asset: "", sourceIn: 0, sourceOut: ticks(4), start: ticks(3),
                            title: Title(text: "字", size: 64), transform: Transform(x: 500, y: 850, opacity: 700))
            func audioOnly(_ path: [String]) -> Bool { path == ["volume"] || path.starts(with: ["keys", "volume"]) }
            func recipe(_ a: Asset, _ layers: [Clip]) throws -> String {
                var doc = Document()
                try Diff(addedAssets: [a]).apply(to: &doc)
                return SegmentPlan.recipeText(layers.map { [$0] }, from: ticks(4), to: ticks(5), in: doc)   // 段 [4, 5)
            }
            let base = try recipe(asset, [clip, card])
            // id 不进配方；out 只决定片段到哪儿为止，这一段用到的素材区间（入点 + 段长）没变；start、in 改了，段头对着的入点就变了。
            var tried: [String] = []
            for (path, changed) in try Self.mutations(of: clip) {
                #expect((try recipe(asset, [changed, card]) == base) == (["id", "out"].contains(path[0]) || audioOnly(path)),
                        "片段字段 \(path)")
                tried.append("c." + path.joined(separator: "."))
            }
            for (path, changed) in try Self.mutations(of: card) {
                #expect((try recipe(asset, [clip, changed]) == base) == ["id", "out"].contains(path[0]), "标题字段 \(path)")
                tried.append("t." + path.joined(separator: "."))
            }
            for (path, changed) in try Self.mutations(of: asset) where path != ["id"] {   // id 是查登记的键
                #expect((try recipe(changed, [clip, card]) == base) == ["path", "bookmark", "modified"].contains(path[0]),
                        "素材字段 \(path)")
                tried.append("a." + path.joined(separator: "."))
            }
            for f in ["c.asset", "c.in", "c.start", "c.volume", "c.transform.scale", "c.keys.x.1.curve", "c.keys.volume.0.v",
                      "c.mask.shape", "c.mask.inverted", "c.blur.region.w", "t.title.text", "t.transform.opacity",
                      "a.fingerprint", "a.media.width", "a.bookmark"] {
                #expect(tried.contains(f), "没试到 \(f)：\(tried)")
            }
        }

        /// 值按内核规范编码展开（字典、数组都往下走），每个叶子字段改一下再解回来：数加 90（旋转也还合法），布尔取反，
        /// 字符串加一个字（枚举换成同一枚举的另一个值），书签换一份。
        static func mutations<T: Codable>(of value: T) throws -> [(path: [String], value: T)] {
            let object = try JSONSerialization.jsonObject(with: try CanonicalJSON.encode(value))
            let enums = [["rect", "ellipse"], ["linear", "hold", "ease"]]
            var out: [(path: [String], value: T)] = []
            func leaves(_ node: Any, _ path: [String]) -> [[String]] {
                if let dict = node as? [String: Any] { return dict.keys.sorted().flatMap { leaves(dict[$0]!, path + [$0]) } }
                if let list = node as? [Any] { return list.indices.flatMap { leaves(list[$0], path + ["\($0)"]) } }
                return [path]
            }
            func changed(_ node: Any, _ path: ArraySlice<String>) -> Any {
                if let key = path.first, var dict = node as? [String: Any] {
                    dict[key] = key == "bookmark" ? Data("别的书签".utf8).base64EncodedString() : changed(dict[key]!, path.dropFirst())
                    return dict
                }
                if let key = path.first, let i = Int(key), var list = node as? [Any] {
                    list[i] = changed(list[i], path.dropFirst())
                    return list
                }
                if let n = node as? NSNumber {
                    return CFGetTypeID(n) == CFBooleanGetTypeID() ? !n.boolValue : NSNumber(value: n.int64Value + 90)
                }
                if let s = node as? String {
                    if let e = enums.first(where: { $0.contains(s) }) { return e.first { $0 != s }! }
                    return s + "x"
                }
                return node
            }
            for path in leaves(object, []) where !path.isEmpty {
                let data = try JSONSerialization.data(withJSONObject: changed(object, path[...]))
                out.append((path, try JSONDecoder().decode(T.self, from: data)))
            }
            return out
        }

        /// 素材换了文件（relink_asset，差异里的 relinked）：带 force 换成别的内容，用到它的段配方都变；只换了位置（同大小、
        /// 同指纹），配方不变（缓存照样命中）。两种都和整条重切一样。
        @Test func relinkRecomputesItsClips() throws {
            var doc = Document()
            try Diff(addedAssets: [Self.asset("a"), Self.asset("b", fingerprint: "1111111111111111")], addedTrack: "v1").apply(to: &doc)
            for (i, asset) in ["a", "b", "a"].enumerated() {
                try Diff(added: [Placed(track: "v1", clip: Clip(id: "c\(i)", asset: asset, sourceIn: 0, sourceOut: ticks(4),
                                                                 start: ticks(Double(i) * 4)))]).apply(to: &doc)
            }
            var plan = SegmentPlan(doc)
            let before = plan.segments.map(\.recipe)
            let moved = RelinkAsset(id: "a", path: "/别处/a.mov", bookmark: Data(), size: 1000, modified: 7, fingerprint: "0123456789abcdef")
            plan.update(try moved.apply(to: &doc), in: doc)
            #expect(plan.segments.map(\.recipe) == before && plan.segments == SegmentPlan(doc).segments)
            let other = RelinkAsset(id: "a", path: "/别处/a2.mov", bookmark: Data(), size: 2000, modified: 8,
                                    fingerprint: "2222222222222222", force: true, reason: "换成重新导出的版本")
            plan.update(try other.apply(to: &doc), in: doc)
            let after = plan.segments.map(\.recipe)
            #expect(after[0] != before[0] && after[1] == before[1] && after[2] != before[2])
            #expect(plan.segments == SegmentPlan(doc).segments && plan.fullRebuilds == 0)
        }

        /// 配方和位置、片段 id 无关；素材指纹、入点、标题文字变了就变；带标题的段有画法版本和 macOS 大版本。
        @Test func recipesFollowContentNotPosition() throws {
            var doc = Document()
            try Diff(addedAssets: [Self.asset("a"), Self.asset("b", fingerprint: "1111111111111111")], addedTrack: "v1").apply(to: &doc)
            try Diff(addedTrack: "t").apply(to: &doc)
            let clips = [("x", "a", 10.0, 0.0), ("y", "a", 10.0, 5.0), ("z", "a", 12.0, 10.0), ("w", "b", 10.0, 15.0)]
            for (id, asset, from, at) in clips {
                try Diff(added: [Placed(track: "v1", clip: Clip(id: id, asset: asset, sourceIn: ticks(from), sourceOut: ticks(from + 5),
                                                                 start: ticks(at)))]).apply(to: &doc)
            }
            _ = try AddText(track: "t", id: "title", start: ticks(20), end: ticks(22), title: Title(text: "片名", size: 80))
                .apply(to: &doc)
            let s = SegmentPlan(doc).segments
            #expect(s.map(\.start) == [0, 5, 10, 15, 20].map { ticks(Double($0)) })
            #expect(s[0].recipe == s[1].recipe)   // 同素材同入点同长度，位置和 id 不同
            #expect(s[1].recipe != s[2].recipe)   // 入点不同
            #expect(s[1].recipe != s[3].recipe)   // 素材指纹不同
            #expect(!s[3].titled && s[4].titled)
            let text = SegmentPlan.recipeText(s[4], in: doc)
            let major = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
            #expect(text.contains("片名") && text.contains(";art=") && text.contains(";os=\(major)"), "\(text)")
            #expect(!SegmentPlan.recipeText(s[3], in: doc).contains(";os="))
            _ = try AddText(track: "t", id: "title2", start: ticks(25), end: ticks(27), title: Title(text: "别的", size: 80))
                .apply(to: &doc)
            let again = SegmentPlan(doc).segments
            #expect(again[4].recipe == s[4].recipe && again.last?.recipe != s[4].recipe)
        }
    }
}

/// 可复现的随机数（SplitMix64）。
struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }

    mutating func next(_ bound: Int) -> Int {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return Int((z ^ (z >> 31)) % UInt64(bound))
    }
}
