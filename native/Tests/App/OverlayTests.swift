// 素材栏右键「叠在画面上」：放到第一条视频轨之上、那段时间空着的视频轨，占着就在最上面新开一条；真的引擎、取帧和
// 导出里贴纸都盖住视频，一步撤销回到原样。视频是冲刺夹具里 8 秒的 4K 片（只读），贴纸是现画的。
import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import Kernel
import Media
import Testing

private let second = TimeBase.perSecond

private var fixture: URL {
    let dir = ProcessInfo.processInfo.environment["EDITING_AGENT_FIXTURES"].flatMap { $0.isEmpty ? nil : $0 }
        ?? "/Volumes/硬盘/剪辑agent/.local-ci/fixtures/sprint-20261209"
    return URL(fileURLWithPath: dir).appendingPathComponent("sample-4k-8s.mov")
}

/// 单色的 16:9 贴纸。
private func sticker(_ name: String, red: CGFloat, blue: CGFloat, in dir: URL) throws -> URL {
    let url = dir.appendingPathComponent(name)
    let ctx = try #require(CGContext(data: nil, width: 320, height: 180, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    ctx.setFillColor(CGColor(srgbRed: red, green: 0.2, blue: blue, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: 320, height: 180))
    let out = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
    CGImageDestinationAddImage(out, try #require(ctx.makeImage()), nil)
    try #require(CGImageDestinationFinalize(out))
    return url
}

/// 整幅画面的平均颜色（缩成一个像素）是红、是蓝，还是都不是。
private func tint(_ image: CGImage) throws -> String {
    var p = [UInt8](repeating: 0, count: 4)
    let ctx = try #require(CGContext(data: &p, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                     space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    ctx.interpolationQuality = .high
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    let red = Int(p[0]) - Int(p[1]), blue = Int(p[2]) - Int(p[1])
    return red > 80 && blue < 50 ? "红" : blue > 80 && red < 50 ? "蓝" : "视频"
}

@Suite struct OverlayTests {
    @Test func overlayPicksAFreeTrackThatNothingCovers() throws {
        var d = Document()
        #expect(TimelineIntent.overlayTrack(free: 0..<second, in: d) == "v1")
        let file = try FileIdentity.read(try sample("素材.mov", bytes: 64).path)
        var music = eightSeconds
        (music.width, music.height) = (0, 0)
        for (id, media) in [("a", eightSeconds), ("m", music)] { _ = try ImportAsset(id: id, identity: file, media: media).apply(to: &d) }
        #expect(d.assets["a"]?.hasPicture == true && d.assets["m"]?.hasPicture == false)
        func put(_ track: String, _ from: Ticks, _ to: Ticks, _ asset: String = "a") throws {
            _ = try InsertClip(track: track, clip: Clip(id: "\(track)-\(from)", asset: asset, sourceIn: 0, sourceOut: (to - from) * second,
                                                        start: from * second)).apply(to: &d)
        }
        func pick(_ from: Ticks, _ to: Ticks) -> String { TimelineIntent.overlayTrack(free: from * second..<to * second, in: d) }
        _ = try AddText(track: "t1", id: "字", start: 0, end: second, title: Title(text: "字", size: 80)).apply(to: &d)
        try put("v1", 0, 4)
        #expect(pick(5, 6) == "v2")          // v1 那时空着也不放：要在第一条视频轨之上
        try put("v2", 0, 3)
        try put("a1", 0, 8, "m")             // 音乐轨不收贴纸，也不挡着 v2
        #expect(pick(3, 6) == "v2" && pick(2, 5) == "v3")
        try put("v3", 3, 5)
        #expect(pick(3, 4) == "v4")          // v2 那时空着，但上面有 v3 的画面压着
        #expect(pick(5, 8) == "v2" && pick(0, 3) == "v3")
    }

    /// 视频 4 秒，播放头在 0.5 秒叠红贴纸（3 秒）：取帧、导出在 1 秒处都是红的，0.25 秒处还是视频；红的占着时再在 1 秒
    /// 叠蓝的，另开一条、盖在红的上面。每次撤销只退一步，文档和画面都回到原样。
    @Test func stickerCoversTheVideoInFramesAndExport() async throws {
        let dir = try scratchDir()
        let engine = try Engine.open(dir.appendingPathComponent("工程.db").path)
        for (id, url) in [("v", fixture), ("红", try sticker("红.png", red: 0.9, blue: 0.2, in: dir)),
                          ("蓝", try sticker("蓝.png", red: 0.2, blue: 0.9, in: dir))] {
            _ = try await engine.perform(ImportAsset(id: id, identity: try FileIdentity.read(url.path), media: try await MediaProbe.info(url)),
                                         actor: "user")
        }
        _ = try await engine.perform(SetCanvas(width: 640, height: 360), actor: "user")
        let queue = EditQueue(engine: engine), grabber = FrameGrabber()
        func send(_ intent: TimelineIntent) async { queue.enqueue(intent) { #expect($0 == .done) }; await queue.drain() }
        func shown(_ tenths: Ticks) async throws -> String {
            let png = try await grabber.frame(await engine.document(), at: tenths * second / 10, maxDimension: 640, format: .png).data
            return try tint(try #require(CGImageSourceCreateWithData(png as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }))
        }
        await send(.append(asset: "v", length: 4 * second))
        let plain = await engine.document(), start = await engine.lastSeq
        #expect(try await shown(10) == "视频")

        await send(.overlay(asset: "红", length: 3 * second, at: second / 2))
        let one = await engine.document()
        #expect(await engine.lastSeq == start + 1 && one.tracks.map(\.id) == ["v1", "v2"])
        #expect(one.track("v2")?.clips.first?.start == second / 2 && one.track("v2")?.end == 7 * second / 2)
        #expect(try await [shown(2), shown(10)] == ["视频", "红"])

        await send(.overlay(asset: "蓝", length: 3 * second, at: second))
        #expect(await engine.document().tracks.map(\.id) == ["v1", "v2", "v3"])
        #expect(try await [shown(2), shown(7), shown(20)] == ["视频", "红", "蓝"])
        let out = dir.appendingPathComponent("成片.mov")
        _ = try await Exporter().export(await engine.document(), to: out)
        let reader = AVAssetImageGenerator(asset: AVURLAsset(url: out))
        (reader.requestedTimeToleranceBefore, reader.requestedTimeToleranceAfter) = (.zero, .zero)
        var exported: [String] = []
        for tenths in [2, 7, 20] { exported.append(try tint(try await reader.image(at: CMTime(value: CMTimeValue(tenths), timescale: 10)).image)) }
        #expect(exported == ["视频", "红", "蓝"])

        _ = try await engine.undo(actor: "user")
        #expect(await engine.document() == one)
        _ = try await engine.undo(actor: "user")
        #expect(await engine.document() == plain)
        #expect(try await shown(10) == "视频")
        await engine.close()
    }
}
