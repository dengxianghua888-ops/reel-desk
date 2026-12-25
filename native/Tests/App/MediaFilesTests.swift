// 素材：打开时用内核的 AssetCheck 核对出「在、挪了、换了、没了」四种情况，按文件名排；导入经 ImportAsset 命令登记、重复的跳过、
// 失败的说清楚。只读，不改原片。作品库和工程库都在外盘临时目录里。
import Agent
import CoreGraphics
import Foundation
import ImageIO
import Kernel
import Media
import Testing

/// 每个测试一个临时目录（test-app.sh 把 TMPDIR 指到这次运行自己的外盘目录）。
func scratchDir(_ name: String = #function) throws -> URL {
    let path = try #require(ProcessInfo.processInfo.environment["TMPDIR"], "没有 TMPDIR，请用 native/scripts/test-app.sh 跑")
    try #require(!path.isEmpty, "TMPDIR 为空")
    let base = URL(fileURLWithPath: path, isDirectory: true)
    let dir = base.appendingPathComponent("\(name.filter(\.isLetter))-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

func sample(_ name: String, bytes: Int, in dir: URL? = nil) throws -> URL {
    let f = try (dir ?? scratchDir()).appendingPathComponent(name)
    try Data((0..<bytes).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ name.count) }).write(to: f)
    return f
}

/// 测试用的媒体属性（真的探测在媒体线，界面不碰）。
let eightSeconds = MediaInfo(duration: 8 * TimeBase.perSecond, width: 1920, height: 1080,
                                     frameDuration: TimeBase.perSecond / 25, variableFrameRate: false, codec: "avc1",
                                     bitDepth: 8, transfer: "BT.709", primaries: "BT.709", matrix: "BT.709",
                                     rotation: 0, hasAudio: true)

private func asset(_ f: URL, id: String = "a") throws -> Asset {
    ImportAsset(id: id, identity: try FileIdentity.read(f.path), media: eightSeconds).asset
}

@Suite struct MediaCheckTests {
    /// 素材栏的清单按文件名排，每个素材的情况就是内核 `AssetCheck.status` 给的（判定只在内核一处，第 8 条）：
    /// 在、挪了（靠书签找到）、换了、没了；找不回和换了的带内核写的原因。
    @Test func listingUsesTheKernelsCheckInFileNameOrder() throws {
        let dir = try scratchDir()
        let names = ["第2期.mov", "第10期.mov", "第11期.wav", "第3期.mov"] // 在、挪了、换了、没了
        let files = try names.map { try sample($0, bytes: 100 + $0.count, in: dir) }
        let assets = try files.enumerated().map { try asset($1, id: "a\($0)") }
        let moved = dir.appendingPathComponent("改名后.mov")
        try FileManager.default.moveItem(at: files[1], to: moved)
        let h = try FileHandle(forWritingTo: files[2])
        try h.seekToEnd()
        try h.write(contentsOf: Data([0]))
        try h.close()
        try FileManager.default.removeItem(at: files[3])

        let listed = MediaFiles.statuses(assets.reversed())
        #expect(listed.map { ($0.0.path as NSString).lastPathComponent } == ["第2期.mov", "第3期.mov", "第10期.mov", "第11期.wav"])
        for (a, status) in listed { #expect(status == AssetCheck.status(a)) }
        let byName = Dictionary(uniqueKeysWithValues: listed.map { (($0.0.path as NSString).lastPathComponent, $0.1) })
        #expect(byName["第2期.mov"] == .available(path: files[0].path))
        // 书签解析出的路径可能带 /private 之类的前缀，按文件身份比
        guard case .moved(let p)? = byName["第10期.mov"] else { Issue.record("应当靠书签找到挪走的文件"); return }
        #expect(URL(fileURLWithPath: p).resolvingSymlinksInPath() == moved.resolvingSymlinksInPath())
        guard case .changed(let path, let why)? = byName["第11期.wav"] else { Issue.record("改过的文件应当算换了"); return }
        #expect(path == files[2].path && !why.isEmpty)
        guard case .missing(let gone)? = byName["第3期.mov"] else { Issue.record("删掉的文件应当算没了"); return }
        #expect(!gone.isEmpty)
    }

    @Test func kindsComeFromTheExtension() {
        #expect(MediaKind(path: "a.MOV") == .video)
        #expect(MediaKind(path: "a.mp4") == .video)
        #expect(MediaKind(path: "a.wav") == .audio)
        #expect(MediaKind(path: "a.png") == .image)
        #expect(MediaKind(path: "a.txt") == .other)
    }
}

@Suite struct MediaImportTests {
    private let gate = FileGate(label: "素材", callbackQueue: DispatchQueue(label: "测试回调"))

    private func work() throws -> (Library, Engine) {
        let lib = try Library.open(try scratchDir().appendingPathComponent("库").path)
        let item = try lib.create(name: "第 12 期")
        return (lib, try lib.open(item.id))
    }

    @Test func importGoesThroughTheCommandLogAndLeavesTheFileAlone() async throws {
        let (lib, engine) = try work()
        let dir = try scratchDir()
        let files = [try sample("甲.mov", bytes: 300_000, in: dir), try sample("乙.mov", bytes: 5000, in: dir)]
        let before = try files.map { try FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date }
        let out = await MediaImport.run(files, into: engine, gate: gate, probe: { _ in eightSeconds }, onSlow: {})
        #expect(out.imported.count == 2 && out.skipped.isEmpty && out.failed.isEmpty)
        let doc = await engine.document()
        #expect(Set(doc.assets.values.map(\.path)) == Set(files.map(\.path)))
        #expect(doc.assets.values.allSatisfy { $0.media == eightSeconds })
        let log = try await engine.entries(after: 0, limit: 10)
        #expect(log.map(\.name) == ["import_asset", "import_asset"])
        let after = try files.map { try FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date }
        #expect(after == before) // 原片只读
        await engine.close()
        lib.close()
    }

    @Test func sameFileTwiceIsSkippedEvenUnderAnotherName() async throws {
        let (lib, engine) = try work()
        let f = try sample("丙.mov", bytes: 2000)
        let copy = f.deletingLastPathComponent().appendingPathComponent("丙-副本.mov")
        try FileManager.default.copyItem(at: f, to: copy)
        _ = await MediaImport.run([f], into: engine, gate: gate, probe: { _ in eightSeconds }, onSlow: {})
        let again = await MediaImport.run([f, copy], into: engine, gate: gate, probe: { _ in eightSeconds }, onSlow: {})
        #expect(again.imported.isEmpty)
        #expect(again.skipped == ["丙.mov", "丙-副本.mov"])
        #expect(await engine.document().assets.count == 1)
        await engine.close()
        lib.close()
    }

    @Test func failuresAreNamedAndWriteNothing() async throws {
        let (lib, engine) = try work()
        let dir = try scratchDir()
        let good = try sample("好.mov", bytes: 1000, in: dir)
        let notMedia = try sample("说明.mov", bytes: 1000, in: dir)
        let gone = dir.appendingPathComponent("不在了.mov")
        struct NotMedia: Error {}
        let out = await MediaImport.run([good, notMedia, gone], into: engine, gate: gate, probe: { url in
            if url.lastPathComponent == "说明.mov" { throw NotMedia() }
            return eightSeconds
        }, onSlow: {})
        #expect(out.imported.count == 1)
        #expect(out.failed.map(\.name) == ["说明.mov", "不在了.mov"])
        #expect(try await engine.entries(after: 0, limit: 10).count == 1)
        await engine.close()
        lib.close()
    }

    /// 图片（用真的探测）：打开面板登记成静图；Agent 的 import_media 复用同一条登记，放 3 秒，能拖到 10 秒。
    @Test func imagesBecomeThreeSecondStillsFromThePanelAndTheAgent() async throws {
        let (lib, engine) = try work()
        let photo = try scratchDir().appendingPathComponent("照片.png")
        let pixels = try #require(CGContext(data: nil, width: 40, height: 30, bitsPerComponent: 8, bytesPerRow: 0,
                                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let file = try #require(CGImageDestinationCreateWithURL(photo as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(file, try #require(pixels.makeImage()), nil)
        try #require(CGImageDestinationFinalize(file))
        let bytes = try Data(contentsOf: photo)
        let probe: MediaImport.Probe = { try await MediaProbe.info($0) }

        let out = await MediaImport.run([photo], into: engine, gate: gate, probe: probe, onSlow: {})
        #expect(out.imported.count == 1 && out.failed.isEmpty, "\(out.failed)")
        let media = try #require(await engine.document().assets.values.first).media
        #expect(media.still && media.width == 40 && media.height == 30 && !media.hasAudio && media.duration == 3 * TimeBase.perSecond)

        let endpoint = WorkEndpoint()
        endpoint.attach(.init(id: "w", name: "第 12 期", engine: engine))
        let plan = try await WorkImporter(endpoint: endpoint, gate: gate, probe: probe)
            .plan(ImportRequest(path: photo.path, track: "v2", at: 0, document: await engine.document()))
        #expect(plan.commands.count == 1)   // 登记过的复用，只放片段
        for command in plan.commands { _ = try await engine.perform(command, actor: "agent") }
        _ = try await engine.perform(TrimClip(clip: plan.clipIDs[0], edge: .outPoint, by: 7 * TimeBase.perSecond, ripple: false), actor: "agent")
        #expect(await engine.document().track("v2")?.end == 10 * TimeBase.perSecond)
        #expect(try Data(contentsOf: photo) == bytes)   // 原片只读
        await engine.close()
        lib.close()
    }
}
