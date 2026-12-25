// 旧作品导入（K-14a）：在测试自己的临时目录里现造一个旧版数据目录，读出作品、出计划、在内存里执行，
// 核对换算和损失清单。不碰真的 ~/Library。
// 样本 Fixtures/legacy-v07-revision.json 是从冻结树 scripts/fixtures/v07-baseline/real-pause-adopted.json 里
// 复制出来的「采用后」那个版本：一条口播切成两段、两条字幕、一段音乐。
import Foundation
@testable import Kernel
import Testing

private let tick: Ticks = 5880
private let video = LegacyFixture.video, music = LegacyFixture.music
private let videoHash = LegacyFixture.videoHash, musicHash = LegacyFixture.musicHash

/// 按计划登记占位素材、执行全部命令。
private func run(_ plan: LegacyPlan) throws -> Document {
    var doc = Document()
    for (id, source) in plan.sources { _ = try ImportAsset(asset: source.placeholder(id: id)).apply(to: &doc) }
    for command in plan.commands { _ = try command.apply(to: &doc) }
    return doc
}

private func describe(_ losses: [LegacyLoss]) -> [String] {
    losses.map { "\($0.kind.rawValue) \($0.element ?? "-") \($0.what)" }
}

@Suite struct LegacyImportTests {
    /// 样本作品：回收站里的不列；画布、两段口播、两条字幕、音乐都换过来，换算对得上；字幕样式、背景色、转场进损失清单。
    @Test func sampleWorkBecomesCommands() throws {
        let f = try LegacyFixture("legacy-sample")
        let store = try LegacyStore(directory: f.root)
        let works = try store.works()
        #expect(works == [LegacyWork(id: f.sample["workId"] as! String, name: "主片", project: "口播",
                                     revision: f.sample["id"] as! String)])
        let plan = try LegacyImport.plan(works[0], in: store)
        #expect(plan.commands.map { type(of: $0).name } == ["set_canvas"] + Array(repeating: "insert_clip", count: 5))
        #expect(plan.sources[music]?.candidates
            == [f.root + "/product/product/blobs/b2/" + musicHash, "/Users/someone/音乐/music-220hz.wav"])

        let doc = try run(plan)
        #expect(doc.canvas == Canvas(width: 1280, height: 720, frameDuration: FrameDuration(value: 1, timescale: 30)))
        #expect(doc.tracks.map(\.id) == ["v1", "t1", "a1"])  // 主轨在最下面，字幕盖在上面
        let tail = try #require(doc.clip("method-edit-25e71838-f4a1-447f-9bf4-e75b923495ce:1:new:1")?.clip)
        #expect(tail.start == 688_000 * tick && tail.sourceIn == 872_000 * tick && tail.duration == 1_000_000 * tick)
        #expect(tail.asset == video && tail.volume == 1000 && tail.transform == Transform())
        let title = try #require(doc.clip("17ffa741-b3a1-4ed4-a1b2-dbbf506be537:0:new:1")?.clip)
        #expect(title.title == Title(text: "保留两遍表达；此字幕跨过待清理停顿", size: 60))  // 字号 5 × 12
        #expect(title.transform == Transform(x: 500, y: 800) && title.duration == 688_000 * tick)  // 216 / 720
        #expect(doc.clip("e87f2693-5a69-4319-b6a2-76ba5bcd08e2")?.clip.duration == 480_000 * tick)
        #expect(plan.lossSummary.map { "\($0.loss.kind.rawValue) \($0.loss.what) ×\($0.count)" } == [
            "approximated 画布背景色 #10151d ×1",
            "approximated 文字样式（字体 Arial、背景） ×2",
            "dropped 字幕样式 ×1",
            "dropped 转场（交叉淡化） ×1",
        ])
        print((["样本作品的损失清单："] + plan.lossLines).joined(separator: "\n"))
    }

    /// 各种换算和该记的损失：不等比缩放、音量超出、贝塞尔、第二个蒙版、别的效果、变速（关键帧不导）、隐藏、
    /// 超出素材、重叠放不上、贴纸、曲库音乐、别的场景、非标准画布；认不得的格式整个跳过。
    @Test func conversionsAndLosses() throws {
        let f = try LegacyFixture("legacy-edges")
        try f.put("work", ["id": "w-edge", "projectId": f.sample["projectId"]!, "name": "边角", "headRevisionId": "r-edge"])
        try f.put("revision", ["id": "r-edge", "document": try JSONSerialization.jsonObject(with: Data(edges.utf8))])
        try f.put("work", ["id": "w-v05", "projectId": f.sample["projectId"]!, "name": "老格式", "headRevisionId": "r-v05"])
        try f.put("revision", ["id": "r-v05", "document": ["engineId": "legacy-v05"]])
        try f.put("assetVersion", ["id": "img", "blobHash": String(repeating: "c3", count: 32), "kind": "image",
                                   "name": "竖图.png", "mediaFacts": ["width": 1080, "height": 1920]])
        // 旁边的库在、表没建（旧版没用到原处引用和效果）：当作没有。
        try Connection(path: f.root + "/product/l2-assets.sqlite").exec("DROP TABLE l2_source_locations")
        try Connection(path: f.root + "/c-command.sqlite").exec("DROP TABLE c_command_work")
        let store = try LegacyStore(directory: f.root)
        let works = Dictionary(uniqueKeysWithValues: try store.works().map { ($0.id, $0) })

        let old = try LegacyImport.plan(works["w-v05"]!, in: store)
        #expect(old.commands.isEmpty && describe(old.losses) == ["skipped - 整个作品（legacy-v05 格式）"])

        let plan = try LegacyImport.plan(works["w-edge"]!, in: store)
        #expect(describe(plan.losses) == [
            "approximated - 画布 1281×720", "approximated - 帧率 48", "dropped - 画布模糊背景", "dropped - 场景「备用」",
            "approximated e1 不等比缩放", "dropped e1 混合模式「正片叠底」", "approximated e1 不透明度关键帧的贝塞尔曲线",
            "approximated e1 音量超出范围", "dropped e1 第 2 个以后的蒙版（1 个）", "approximated e1 蒙版羽化",
            "dropped e1 效果「vignette」",
            "dropped e2 变速 ×2", "dropped e2 变速片段上的关键帧", "approximated e2 隐藏的画面",
            "approximated e3 片段结尾",
            "approximated tx 文字上的模糊", "dropped s1 贴纸", "approximated e5 横竖缩放关键帧的曲线不同",
            "approximated e7 模糊", "dropped m1 曲库音乐「鼓点」",
            "dropped e4 从 0:02.1 开始的片段",  // 和 e3 重叠，试跑时放不上
        ])
        let doc = try run(plan)
        #expect(doc.canvas == Canvas(width: 1280, height: 720, frameDuration: FrameDuration(value: 1, timescale: 50)))
        let e1 = try #require(doc.clip("e1")?.clip)
        #expect(e1.transform == Transform(x: 600, y: 500, scale: 1500, rotation: 450, opacity: 500))  // 500 + 128 / 1281 × 1000
        #expect(e1.volume == 4000)  // +20 dB 截到 4000
        #expect(e1.keys[.opacity] == [Keyframe(t: 120_000 * tick, v: 0, curve: .ease), Keyframe(t: 180_000 * tick, v: 1000)])
        // 横向位置向后外推：片段结尾（素材时间 240000）补一个，128.1 像素 → 600
        #expect(e1.keys[.x] == [Keyframe(t: 120_000 * tick, v: 500), Keyframe(t: 180_000 * tick, v: 550),
                                Keyframe(t: 240_000 * tick, v: 600)])
        // 羽化 36 画布像素 ÷ 片段画面短边 1080（720 放进画布再 ×1.5）；蒙版的 scale 旧版不用，宽高照搬
        #expect(e1.mask == Mask(shape: .ellipse, x: 600, y: 300, w: 500, h: 400, rotation: -900, feather: 33, inverted: true))
        #expect(e1.blur == Blur(amount: 10))  // 强度 54：σ 10.8 像素 / 1080
        let e2 = try #require(doc.clip("e2")?.clip)
        #expect(e2.keys.isEmpty && e2.transform.opacity == 0 && e2.volume == 501)  // -6 dB
        let e3 = try #require(doc.clip("e3")?.clip)
        #expect(e3.sourceOut == 1_872_000 * tick)  // 截到素材结尾
        // 音量 -60 → 0 dB：在 dB 上等分成 20 段，正中是 -30 dB（增益 31.6‰），不是增益的平均
        let ramp = e3.keys[.volume]
        try #require(ramp.count == 21)
        #expect(ramp.first?.v == 1 && ramp.last?.v == 1000)
        #expect(ramp[10] == Keyframe(t: 1_830_000 * tick, v: 32))
        #expect(doc.clip("tx")?.clip.blur == Blur(amount: 10))  // 文字的模糊按 16:9 换算
        #expect(doc.clip("e7")?.clip.blur == Blur(amount: 10))  // 竖图 405×720：σ 2.28 和 7.2 的几何平均 ÷ 405
        #expect(doc.clip("e4") == nil)
        #expect(doc.clip("e5")?.track == "v3" && doc.clip("e6")?.track == "v2")  // overlay[0] 在最上面，最后放
        // 静音轨上从视频分离出来的声音：音量 0、音量关键帧去掉（不然会把声音放出来），画面不透明度 0。
        let a2 = try #require(doc.clip("a2")?.clip)
        #expect(a2.volume == 0 && a2.keys.isEmpty && a2.transform.opacity == 0 && a2.asset == video)
        #expect(plan.sources[video]?.candidates == [f.root + "/product/product/blobs/a1/" + videoHash])
    }
}

/// 边角样本：画布 1281×720、48 帧、模糊背景；主场景之外还有一个场景。
private let edges = """
{"engineId": "opencut", "assetBindings": {"m-video": {"assetVersionId": "\(video)"}, "m-img": {"assetVersionId": "img"}},
 "nativePayload": {"settings": {"canvasSize": {"width": 1281, "height": 720}, "fps": {"numerator": 48, "denominator": 1},
                                "background": {"type": "blur"}},
  "scenes": [{"id": "s-other", "name": "备用", "isMain": false, "tracks": {}},
   {"id": "s-main", "name": "主场景", "isMain": true, "bookmarks": [], "tracks": {
    "main": {"type": "video", "elements": [
     {"id": "e1", "type": "video", "mediaId": "m-video", "startTime": 0, "duration": 120000, "trimStart": 120000,
      "params": {"transform.positionX": 128, "transform.scaleX": 2, "transform.scaleY": 1, "transform.rotate": 45,
                 "opacity": 0.5, "volume": 20, "blendMode": "multiply"},
      "animations": {"opacity": {"keys": [{"time": 0, "value": 0, "segmentToNext": "bezier"},
                                          {"time": 60000, "value": 1, "segmentToNext": "linear"}]},
                     "transform.positionX": {"extrapolation": {"before": "hold", "after": "linear"},
                       "keys": [{"time": 0, "value": 0, "segmentToNext": "linear"},
                                {"time": 60000, "value": 64.05, "segmentToNext": "linear"}]}},
      "masks": [{"type": "ellipse", "params": {"centerX": 0.1, "centerY": -0.2, "width": 0.5, "height": 0.4,
                                               "rotation": 270, "scale": 2, "feather": 36, "inverted": true}},
                {"type": "heart", "params": {}}],
      "effects": [{"type": "blur", "enabled": true, "params": {"intensity": 54}}, {"type": "vignette", "enabled": true},
                  {"type": "sepia", "enabled": false}]},
     {"id": "e2", "type": "video", "mediaId": "m-video", "startTime": 120000, "duration": 120000, "trimStart": 0,
      "hidden": true, "retime": {"rate": 2}, "params": {"volume": -6},
      "animations": {"transform.positionX": {"keys": [{"time": 0, "value": 10, "segmentToNext": "linear"}]}}},
     {"id": "e3", "type": "video", "mediaId": "m-video", "startTime": 240000, "duration": 120000, "trimStart": 1800000,
      "params": {}, "animations": {"volume": {"keys": [{"time": 0, "value": -60, "segmentToNext": "linear"},
                                                        {"time": 60000, "value": 0, "segmentToNext": "linear"}]}}},
     {"id": "e4", "type": "video", "mediaId": "m-video", "startTime": 250000, "duration": 10000, "trimStart": 0,
      "params": {}}]},
    "overlay": [
     {"type": "video", "elements": [{"id": "e5", "type": "video", "mediaId": "m-video", "startTime": 0, "duration": 1000,
       "animations": {"transform.scaleX": {"keys": [{"time": 0, "value": 1, "segmentToNext": "step"}, {"time": 500, "value": 2}]},
                      "transform.scaleY": {"keys": [{"time": 0, "value": 1, "segmentToNext": "linear"}, {"time": 500, "value": 2}]}}},
       {"id": "e7", "type": "image", "mediaId": "m-img", "startTime": 2000, "duration": 1000,
        "effects": [{"type": "blur", "enabled": true, "params": {"intensity": 54}}]}]},
     {"type": "video", "elements": [{"id": "e6", "type": "video", "mediaId": "m-video", "startTime": 0, "duration": 1000}]},
     {"type": "graphic", "elements": [{"id": "s1", "type": "sticker", "startTime": 0, "duration": 1000}]},
     {"type": "text", "elements": [{"id": "tx", "type": "text", "startTime": 0, "duration": 1000, "params": {"content": "标题"},
       "effects": [{"type": "blur", "enabled": true, "params": {"intensity": 54}}]}]}],
    "audio": [{"type": "audio", "muted": true, "elements": [
     {"id": "m1", "type": "audio", "sourceType": "library", "name": "鼓点", "sourceUrl": "https://example.invalid/a.mp3",
      "startTime": 0, "duration": 1000},
     {"id": "a2", "type": "audio", "sourceType": "upload", "mediaId": "m-video", "startTime": 0, "duration": 120000,
      "trimStart": 0, "params": {"volume": 0},
      "animations": {"volume": {"keys": [{"time": 0, "value": 0, "segmentToNext": "linear"}]}}}]}]}}]}}
"""

// MARK: - 复制旧库（K-14b）

@Suite struct LegacyCopyTests {
    /// 复制、读副本、给每个作品出计划、删副本以后，原目录里每个文件逐字节不变，也没多出文件（-wal、-shm 也算）。
    /// 副本只读打开，写不进去；文档单独存的作品读得出来；blobs 下的素材路径指回原目录。
    @Test func readingLeavesTheOriginalUntouched() throws {
        let old = try LegacyFixture.crashed("legacy-copy")
        #expect(FileManager.default.fileExists(atPath: old + "/product/workspace-product.sqlite-wal"))
        let before = try LegacyFixture.contents(old)
        let library = try scratchDirectory("legacy-copy-library")
        let copy = try LegacyCopy.make(from: old, library: library)
        #expect((copy.directory as NSString).deletingLastPathComponent.hasSuffix("/legacy-import"))
        do {
            let store = try copy.open()
            let works = try store.works()
            #expect(works.map(\.name) == ["主片", "旁白"])
            for work in works { #expect(try LegacyImport.plan(work, in: store).commands.count == 6) }
            #expect(try LegacyImport.plan(works[0], in: store).sources[video]?.candidates
                == [old + "/product/product/blobs/a1/" + videoHash])
            let db = try Connection(path: copy.directory + "/" + LegacyCopy.databases[0], readOnly: true)
            #expect(throws: KernelError.self) { try db.exec("CREATE TABLE t(a)") }
            #expect(throws: KernelError.self) { _ = try Connection(path: library + "/none.sqlite", readOnly: true) }
            #expect(!FileManager.default.fileExists(atPath: library + "/none.sqlite"))
        }
        copy.remove()
        #expect(!FileManager.default.fileExists(atPath: copy.directory))
        #expect(try LegacyFixture.contents(old) == before)
    }

    /// 复制时旧版往库里写了（大小、修改时间变了），或者库坏了，都停，不留半份，原目录不动。
    @Test func copyStopsWhenTheOldDataChangesOrIsBroken() throws {
        let library = try scratchDirectory("legacy-busy-library")
        let busy = try LegacyFixture.crashed("legacy-busy")
        var writing = FormatBackup.standard
        writing.clone = { from, to in
            try FileManager.default.copyItem(atPath: from, toPath: to)
            guard from.hasSuffix("c-command.sqlite") else { return }
            let wal = try FileHandle(forWritingTo: URL(fileURLWithPath: busy + "/product/workspace-product.sqlite-wal"))
            try wal.seekToEnd()
            try wal.write(contentsOf: Data([0]))
            try wal.close()
        }
        #expect(throws: KernelError.self) { _ = try LegacyCopy.make(from: busy, library: library, backup: writing) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: library + "/legacy-import").isEmpty)

        let broken = try LegacyFixture.crashed("legacy-broken")
        let l2 = try Connection(path: broken + "/product/l2-assets.sqlite")  // 不是 WAL 库：多写几页，再写坏一页
        try l2.exec("CREATE TABLE filler(t TEXT); WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n "
                    + "WHERE i < 400) INSERT INTO filler SELECT hex(zeroblob(100)) FROM n")
        l2.close()
        let page = try FileHandle(forWritingTo: URL(fileURLWithPath: broken + "/product/l2-assets.sqlite"))
        try page.seek(toOffset: 4096 * 3)
        try page.write(contentsOf: Data(repeating: 0x55, count: 4096))
        try page.close()
        let before = try LegacyFixture.contents(broken)
        #expect(throws: KernelError.self) { _ = try LegacyCopy.make(from: broken, library: library) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: library + "/legacy-import").isEmpty)
        #expect(try LegacyFixture.contents(broken) == before)
    }

    /// 作品库目录不能是旧数据目录，也不能在它里面；产品默认的布局（旧的在作品库目录的 data/ 里）可以。
    @Test func libraryAndOldDirectoryStayApart() throws {
        let library = try scratchDirectory("legacy-apart")
        let old = try LegacyFixture.crashed("legacy-apart", at: library + "/data")
        let before = try LegacyFixture.contents(old)
        #expect(throws: KernelError.self) { _ = try LegacyCopy.make(from: old, library: old) }
        #expect(throws: KernelError.self) { _ = try LegacyCopy.make(from: old + "/", library: old + "/product") }
        let copy = try LegacyCopy.make(from: old, library: library)
        #expect(copy.directory.hasPrefix(((library as NSString).resolvingSymlinksInPath) + "/legacy-import/copy-"))
        copy.remove()
        #expect(try LegacyFixture.contents(old) == before)
    }

    /// 界面决定出不出「导入旧作品」用的判断，和 make 开头查的是同一条：认得出的 make 能复制，认不出的 make 也拒绝。
    @Test func legacyDirectoryIsRecognizedTheWayMakeChecksIt() throws {
        let library = try scratchDirectory("legacy-recognize")
        let old = try LegacyFixture.crashed("legacy-recognize", at: library + "/data")
        #expect(LegacyCopy.isLegacyDirectory(old) && LegacyCopy.isLegacyDirectory(old + "/"))
        try LegacyCopy.make(from: old + "/", library: library).remove()
        let folder = library + "/假的"
        try FileManager.default.createDirectory(atPath: folder + "/product/workspace-product.sqlite",
                                                withIntermediateDirectories: true)
        for path in [library, old + "/product", library + "/没有", folder] {
            #expect(!LegacyCopy.isLegacyDirectory(path), "\(path)")
            #expect(throws: KernelError.self) { _ = try LegacyCopy.make(from: path, library: library) }
        }
    }
}
