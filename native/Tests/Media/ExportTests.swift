// 导出：纯剪切和重编码的成片系统能打开、时长对、音画一样长；接缝处 0 黑帧 0 重复帧（ffmpeg 逐帧校验，照验证五）；
// 音频按包时间戳摆放；进度、取消、出错时不留半截文件。成片写在本次运行的临时目录里，测完就删。
// 4K 接缝和 H.264 三种编码器配置要逐帧解码，多次导出合计可能超过 5 秒。
// 长 GOP 剪接回退也连导多次，用子进程的闹钟保护整个测试。
import AVFoundation
import CoreGraphics
import Foundation
import Kernel
@testable import Media
import Testing

extension MediaTests {
    @Suite(.serialized) struct ExportTests {
        /// 8 秒 4K 样片（HEVC Main10、变帧、没有 B 帧、关键帧每秒一个）切三段，三个切点都不在关键帧上。
        static let fourKPieces = [(0.37, 2.6), (3.41, 5.2), (6.23, 7.5)]

        func contiguous(_ asset: String, _ url: URL, _ pieces: [(Double, Double)]) async throws -> Document {
            var at = 0.0
            var clips: [(track: String, id: String, asset: String, in: Double, out: Double, at: Double)] = []
            for (k, p) in pieces.enumerated() {
                clips.append(("v1", "c\(k)", asset, p.0, p.1, at))
                at += p.1 - p.0
            }
            return try await document(clips, assets: [asset: url])
        }

        func outputPath(_ name: String) throws -> URL {
            try Env.scratch("export").appendingPathComponent(name)
        }

        private func smallClipWith16kMonoPCM(in dir: URL) async throws -> Document {
            let src = dir.appendingPathComponent("source.mov")
            try await run(Env.ffmpeg, ["-v", "error", "-f", "lavfi", "-i", "testsrc=s=320x240:r=30:d=1",
                                       "-f", "lavfi", "-i", "sine=r=16000:d=1", "-c:a", "pcm_s16le",
                                       "-c:v", "libx264", "-pix_fmt", "yuv420p", "-bf", "0", src.path])
            return try await contiguous("a", src, [(0, 1)])
        }

        @Test func exportsSmallClipWith16kMonoPCM() async throws {
            let out = try outputPath("first.mp4")
            let dir = out.deletingLastPathComponent()
            defer { try? FileManager.default.removeItem(at: dir) }
            let doc = try await smallClipWith16kMonoPCM(in: dir)
            let exporter = Exporter()
            let first = try await exporter.export(doc, to: out)
            #expect(first.path == .passthrough && first.videoCodec == "avc1")
            #expect(first.note?.contains("48000 bps") == true)
            #expect(first.duration == second && first.videoFrames == 30 && first.audioSamples == 16_000)
            try await expectPlayable(out, duration: 1, frames: 30)
            let facts = try await MediaProbe.probe(out)
            #expect(facts.audio?.sampleRate == 16_000 && facts.audio?.channels == 1)
            let again = dir.appendingPathComponent("again.mp4")
            _ = try await exporter.export(doc, to: again)
            let packets = try await VolumeTests.aacPackets(out)
            try #require(!packets.isEmpty)
            #expect(try await VolumeTests.aacPackets(again).map(\.bytes) == packets.map(\.bytes))
        }

        private func h264Fixture(_ encoding: String, in dir: URL, duration: Int = 3) async throws -> URL {
            let src = dir.appendingPathComponent("\(encoding).mov")
            let codec = encoding == "videotoolbox" ? ["-c:v", "h264_videotoolbox", "-profile:v", "baseline"]
                : ["-c:v", "libx264", "-profile:v", encoding, "-sc_threshold", "0"]
            try await run(Env.ffmpeg, ["-nostdin", "-v", "error", "-f", "lavfi", "-i", "testsrc=s=320x240:r=30:d=\(duration)",
                                       "-f", "lavfi", "-i", "sine=r=16000:d=\(duration)", "-c:a", "pcm_s16le"]
                          + codec + ["-pix_fmt", "yuv420p", "-bf", "0", "-g", "30", src.path])
            return src
        }

        @Test func transcodesRepeatedLongGOPCuts() async throws {
            let dir = try Env.scratch("transcode-cuts")
            defer { try? FileManager.default.removeItem(at: dir) }
            let src = dir.appendingPathComponent("source.mov")
            try await run(Env.ffmpeg, ["-nostdin", "-v", "error", "-f", "lavfi", "-i", "testsrc2=s=320x240:r=30:d=26",
                                       "-f", "lavfi", "-i", "sine=r=16000:d=26", "-c:a", "pcm_s16le",
                                       "-c:v", "libx264", "-preset", "ultrafast", "-threads:v", "2",
                                       "-pix_fmt", "yuv420p", "-bf", "0", "-g", "250", "-sc_threshold", "0", src.path])
            try await run("/usr/bin/perl", ["-e", "alarm shift; exec @ARGV or die $!", "25",
                                           CommandLine.arguments[0], "--transcode-cut-fixture", dir.path])
            for index in 0..<5 {
                try await expectPlayable(dir.appendingPathComponent("cut-\(index).mp4"), duration: 659.0 / 30, frames: 659)
            }
        }

        func exportCutFixture(in dir: URL) async throws {
            let src = dir.appendingPathComponent("source.mov")
            let frames = [(0, 165), (182, 307), (328, 499), (519, 706), (769, 780)]
            let pieces = frames.map { (Double($0.0) / 30, Double($0.1) / 30) }
            let doc = try await contiguous("a", src, pieces)
            let exporter = Exporter()
            for index in 0..<5 {
                let out = dir.appendingPathComponent("cut-\(index).mp4")
                let result = try await exporter.export(doc, to: out)
                guard result.path == .transcode, result.note?.contains("H.264 参数集不一致") == true,
                      result.reencodedFrames == 659, result.audioSamples == 351_467 else {
                    throw SampleError(description: "第 \(index + 1) 次回退导出：\(result)")
                }
            }
        }

        @Test(.serialized, arguments: ["high", "baseline", "videotoolbox"])
        func decodesH264AfterDeletingMiddle(encoding: String) async throws {
            let dir = try Env.scratch("h264-cut")
            defer { try? FileManager.default.removeItem(at: dir) }
            let src = try await h264Fixture(encoding, in: dir)
            let uncut = try await contiguous("a", src, [(0, 3)])
            let exporter = Exporter()
            var aligned = uncut
            _ = try RippleDelete(start: ticks(0.5), end: second, newID: "aligned").apply(to: &aligned)
            let direct = dir.appendingPathComponent("aligned.mp4")
            let directResult = try await exporter.export(aligned, to: direct, options: .init(mode: .passthrough))
            #expect(directResult.path == .passthrough && directResult.reencodedFrames == 0)
            try await expectPlayable(direct, duration: 2.5, frames: 75)

            var doc = uncut
            _ = try RippleDelete(start: ticks(0.5), end: ticks(1.4), newID: "unaligned").apply(to: &doc)
            let out = dir.appendingPathComponent("cut.mp4")
            let first = try await exporter.export(doc, to: out)
            try await expectPlayable(out, duration: 2.1, frames: 63)
            #expect(first.path == .transcode && first.reencodedFrames == 63)
            #expect(first.note?.contains("H.264 参数集不一致") == true)
            #expect(first.note?.contains("改用整段重编码") == true)

            guard encoding == "baseline" else { return }
            let again = dir.appendingPathComponent("again.mp4")
            _ = try await exporter.export(doc, to: again)
            let packets = try await VolumeTests.aacPackets(out).map(\.bytes)
            try #require(!packets.isEmpty)
            #expect(try await VolumeTests.aacPackets(again).map(\.bytes) == packets)

            let forced = dir.appendingPathComponent("forced.mp4")
            let error = await #expect(throws: MediaError.self) {
                try await exporter.export(doc, to: forced, options: .init(mode: .passthrough))
            }
            #expect(error?.description.contains("参数集") == true)
            let contents = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            #expect(Set(contents) == Set([src, direct, out, again].map(\.lastPathComponent)))
        }

        @Test func refusesMixedAVCConfigurationsForKeyframeCuts() async throws {
            let dir = try Env.scratch("mixed-h264")
            defer { try? FileManager.default.removeItem(at: dir) }
            let high = try await h264Fixture("high", in: dir, duration: 1)
            let baseline = try await h264Fixture("baseline", in: dir, duration: 1)
            let doc = try await document([("v1", "a", "h", 0, 1, 0), ("v1", "b", "b", 0, 1, 1)],
                                         assets: ["h": high, "b": baseline])
            let out = dir.appendingPathComponent("cut.mov")
            let result = try await Exporter().export(doc, to: out)
            #expect(result.path == .transcode && result.reencodedFrames == 60)
            #expect(result.note?.contains("参数集") == true)
            try await expectPlayable(out, duration: 2, frames: 60)
        }

        @Test(.serialized, arguments: [1, 2, 3]) func retriesRejectedVideoSize(rejections: Int) async throws {
            let out = try outputPath("retry.mp4")
            let dir = out.deletingLastPathComponent()
            defer { try? FileManager.default.removeItem(at: dir) }
            let doc = try await smallClipWith16kMonoPCM(in: dir)
            let exporter = Exporter { cfg in
                if rejections == 3 || (cfg.codec == kCMVideoCodecType_HEVC && (cfg.width == 318 || rejections == 2)) {
                    let format = "\(MediaProbe.fourCC(cfg.codec)) \(cfg.width)×\(cfg.height)"
                    throw HardwareEncoder.FormatRejection(configuration: format, stage: "准备编码", status: -12902)
                }
                return try HardwareEncoder(cfg)
            }
            let options = ExportOptions(mode: .transcode, maxLongSide: 318, maxShortSide: 240)
            if rejections == 3 {
                let error = await #expect(throws: MediaError.self) { try await exporter.export(doc, to: out, options: options) }
                #expect(error?.description.contains("hvc1 304×240") == true)
                #expect(error?.description.contains("avc1 318×238") == true)
                #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["source.mov"])
                return
            }
            let r = try await exporter.export(doc, to: out, options: options)
            let video = try #require(try await MediaProbe.probe(out).video)
            let rejectAligned = rejections == 2
            let expected = rejectAligned ? "avc1" : "hvc1"
            #expect(video.codec == expected && r.videoCodec == expected)
            #expect(video.width == (rejectAligned ? 318 : 304) && video.height == (rejectAligned ? 238 : 240))
            #expect(r.note?.contains("318×238") == true && r.note?.contains("改用 \(expected)") == true)
            #expect(r.note?.contains("304×240") == true)
            try await expectPlayable(out, duration: 1, frames: 30)
            let left = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            #expect(Set(left) == ["source.mov", "retry.mp4"])
        }

        @Test func cutFourKKeepsEveryFrameAcrossCuts() async throws {
            let out = try outputPath("cut.mov")
            defer { try? FileManager.default.removeItem(at: out.deletingLastPathComponent()) }
            let doc = try await contiguous("k", Sample.fourK, Self.fourKPieces)
            let log = ProgressLog()
            let r = try await Exporter().export(doc, to: out) { log.add($0) }
            #expect(r.path == .passthrough && r.note == nil)
            // 只重编切点到下一个关键帧（整秒）那一截：(1 − 0.37) + (4 − 3.41) + (7 − 6.23) = 1.99 秒，占成片 5.29 秒的 37.6%。
            let share = Double(r.reencodedFrames) / Double(r.videoFrames)
            #expect(abs(share - 1.99 / 5.29) < 0.03, "重编 \(r.reencodedFrames) / \(r.videoFrames) 帧")
            #expect(log.all == log.all.sorted() && log.all.last == 1)
            let report = try await ffmpegCheck(out, source: Sample.fourK, pieces: Self.fourKPieces)
            expectCleanJoins(report, exact: true)
            #expect(report.max_pts_err_ms < 0.1)
            expectAudioInPlace(report.audio)
            try await expectPlayable(out, duration: 2.23 + 1.79 + 1.27, frames: report.expected_frames)
        }

        @Test func transcodeFourKTo1080pHEVC() async throws {
            let out = try outputPath("transcode.mov")
            defer { try? FileManager.default.removeItem(at: out.deletingLastPathComponent()) }
            let pieces = [(0.37, 2.6), (3.41, 5.2)]
            let doc = try await contiguous("k", Sample.fourK, pieces)
            let r = try await Exporter().export(doc, to: out, options: .init(mode: .transcode))
            #expect(r.path == .transcode && r.reencodedFrames == r.videoFrames)
            let facts = try await MediaProbe.probe(out)
            let video = try #require(facts.video)
            #expect(video.width == 1920 && video.height == 1080 && video.codec == "hvc1" && video.bitDepth == 10)
            let report = try await ffmpegCheck(out, source: Sample.fourK, pieces: pieces)
            expectCleanJoins(report, exact: false)
            expectAudioInPlace(report.audio)
            try await expectPlayable(out, duration: 2.23 + 1.79, frames: report.expected_frames)
            // GPU 缩到 1080p：两段各取一帧，和源片缩小后整帧一致（不偏色、不错位、亮度色度两个平面都缩对）。
            let size = CGSize(width: 960, height: 540), whole = CGRect(origin: .zero, size: size)
            for (t, sourceT) in [(1.0, 1.37), (3.0, 4.18)] {
                let got = try await grayFrame(out, at: t, size: size), want = try await grayFrame(Sample.fourK, at: sourceT, size: size)
                #expect(meanDiff(got, want, in: whole, width: size.width) < 3, "成片 \(t) 秒")
            }
        }

        /// 缩得比一半还多（4K 到 640×360）走 Lanczos：画面照样和源片一致。
        @Test func transcodeScalesFarDown() async throws {
            let out = try outputPath("small.mov")
            defer { try? FileManager.default.removeItem(at: out.deletingLastPathComponent()) }
            var options = ExportOptions(mode: .transcode)
            options.maxLongSide = 640
            options.maxShortSide = 360
            _ = try await Exporter().export(try await contiguous("k", Sample.fourK, [(1.0, 2.0)]), to: out, options: options)
            let video = try #require(try await MediaProbe.probe(out).video)
            #expect(video.width == 640 && video.height == 360 && video.bitDepth == 10)
            let size = CGSize(width: 640, height: 360)
            let got = try await grayFrame(out, at: 0.5, size: size), want = try await grayFrame(Sample.fourK, at: 1.5, size: size)
            #expect(meanDiff(got, want, in: CGRect(origin: .zero, size: size), width: size.width) < 3)
        }

        /// 源片音频时间戳上的空洞（第 94 包后 512 个采样）在成片里留在原位，前后的声音都不提前不推后。
        @Test func audioTimestampGapStaysInPlace() async throws {
            let edit = try await Sample.edit.url()
            let out = try outputPath("gap-audio.mov")
            defer { try? FileManager.default.removeItem(at: out.deletingLastPathComponent()) }
            let pieces = [(0.0, 0.5), (1.0, 2.3)]   // 两段从关键帧开始，第二段跨过 2.005 秒的空洞
            let r = try await Exporter().export(try await contiguous("e", edit, pieces), to: out)
            #expect(r.path == .passthrough)
            let report = try await ffmpegCheck(out, source: edit, pieces: pieces)
            expectCleanJoins(report, exact: true)
            expectAudioInPlace(report.audio)
            #expect(report.audio.align_offset_samples == 0)
            try await expectPlayable(out, duration: 1.8, frames: report.expected_frames)
        }

        /// 时间线有空档：自动改走重编码，空档是黑场，声音是静音，小片不放大。
        @Test func gapFallsBackToTranscodeWithBlack() async throws {
            let edit = try await Sample.edit.url()
            let out = try outputPath("gap.mp4")
            defer { try? FileManager.default.removeItem(at: out.deletingLastPathComponent()) }
            let doc = try await document([("v1", "a", "e", 0.5, 1.5, 0), ("v1", "b", "e", 3.0, 4.2, 1.5)], assets: ["e": edit])
            let r = try await Exporter().export(doc, to: out)
            #expect(r.path == .transcode)
            #expect(r.note?.contains("空档") == true)
            let video = try #require(try await MediaProbe.probe(out).video)
            #expect(video.width == 640 && video.height == 360 && video.bitDepth == 8)
            try await expectPlayable(out, duration: 2.7, frames: r.videoFrames)
            #expect(try await meanLuma(out, at: 1.25) < 20)
            #expect(try await meanLuma(out, at: 0.5) > 40)
            #expect(try await meanLuma(out, at: 2.0) > 40)
        }

        /// 只走管线不写盘（计时用）：不建文件，帧数、重编帧数、采样数和真写一样。
        @Test func discardOutputRunsThePipelineWithoutAFile() async throws {
            let edit = try await Sample.edit.url()
            let out = try outputPath("dry.mov")
            defer { try? FileManager.default.removeItem(at: out.deletingLastPathComponent()) }
            let doc = try await contiguous("e", edit, [(0, 0.5), (1, 2.3)])
            var options = ExportOptions()
            options.discardOutput = true
            let dry = try await Exporter().export(doc, to: out, options: options)
            #expect(!FileManager.default.fileExists(atPath: out.path))
            let real = try await Exporter().export(doc, to: out)
            #expect(dry.path == .passthrough && dry.videoFrames == real.videoFrames && dry.reencodedFrames == real.reencodedFrames)
            #expect(dry.audioSamples == real.audioSamples && dry.bytes > 0)
        }

        @Test func cancelStopsAndRemovesPartialFile() async throws {
            let out = try outputPath("cancel.mov")
            defer { try? FileManager.default.removeItem(at: out.deletingLastPathComponent()) }
            let doc = try await contiguous("k", Sample.fourK, [(0.37, 7.5)])
            let (started, signal) = AsyncStream.makeStream(of: Void.self)
            let job = Task {
                defer { signal.finish() }
                return try await Exporter().export(doc, to: out, options: .init(mode: .transcode)) {
                    if $0 >= 0.2 { signal.yield() }
                }
            }
            for await _ in started { break }
            job.cancel()
            await #expect(throws: CancellationError.self) { try await job.value }
            #expect(try FileManager.default.contentsOfDirectory(atPath: out.deletingLastPathComponent().path) == [])   // 私有目录也清了
        }

        @Test func refusesWhatItCannotDo() async throws {
            let edit = try await Sample.edit.url()
            let dir = try Env.scratch("export-refuse")
            defer { try? FileManager.default.removeItem(at: dir) }
            let exporter = Exporter()
            let doc = try await contiguous("e", edit, [(0.5, 1.0)])
            let existing = dir.appendingPathComponent("exists.mov")
            try Data().write(to: existing)
            await #expect(throws: MediaError.self) { try await exporter.export(doc, to: existing) }
            #expect(try Data(contentsOf: existing).isEmpty)   // 没被覆盖
            let twoTracks = try await document([("v1", "a", "e", 0, 1, 0), ("v2", "b", "e", 2, 3, 0.5)], assets: ["e": edit])
            let forced = dir.appendingPathComponent("forced.mov")
            await #expect(throws: MediaError.self) {
                try await exporter.export(twoTracks, to: forced, options: .init(mode: .passthrough))
            }
            #expect(!FileManager.default.fileExists(atPath: forced.path))
            #expect(ExportOptions.preset("hevc-1080p")?.mode == .transcode && ExportOptions.preset("什么") == nil)
        }

        /// 输出路径是素材（原路径、指向它的符号链接、硬链接）就拒绝，素材一字节不动；导出途中输出路径上冒出别的文件，
        /// 那个文件原样留着、成片不覆盖它；正常导出成片完整落在输出路径，私有目录清干净。
        @Test func neverTouchesOtherFiles() async throws {
            let dir = try Env.scratch("export-target")
            defer { try? FileManager.default.removeItem(at: dir) }
            let asset = dir.appendingPathComponent("素材.mov")
            try FileManager.default.copyItem(at: try await Sample.edit.url(), to: asset)
            let original = try Data(contentsOf: asset)
            let doc = try await contiguous("e", asset, [(0.5, 1.5)])
            let link = dir.appendingPathComponent("链接.mov")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: asset)
            let hard = dir.appendingPathComponent("硬链接.mov")
            try FileManager.default.linkItem(at: asset, to: hard)
            let exporter = Exporter()
            for target in [asset, link, hard] {
                let error = await #expect(throws: MediaError.self) { try await exporter.export(doc, to: target) }
                #expect(error.map { "\($0)".contains("这是素材文件") } == true, "\(String(describing: error))")
            }
            let out = dir.appendingPathComponent("成片.mov")
            let other = Data("别人的文件".utf8)
            let error = await #expect(throws: MediaError.self) {
                try await exporter.export(doc, to: out) { _ in try? other.write(to: out, options: .withoutOverwriting) }
            }
            #expect(error.map { "\($0)".contains("已存在") } == true, "\(String(describing: error))")
            #expect(try Data(contentsOf: out) == other)
            try FileManager.default.removeItem(at: out)
            let r = try await exporter.export(doc, to: out)
            try await expectPlayable(out, duration: 1.0, frames: r.videoFrames)
            #expect(try Data(contentsOf: asset) == original)
            let left = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
            #expect(left == ["成片.mov", "硬链接.mov", "素材.mov", "链接.mov"].sorted(), "\(left)")
        }
    }
}

/// 成片 `seconds` 处那一帧的平均亮度（0–255）。
func meanLuma(_ url: URL, at seconds: Double) async throws -> Double {
    let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
    generator.requestedTimeToleranceBefore = .zero
    generator.requestedTimeToleranceAfter = .zero
    let image = try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
    let w = 64, h = 36
    var pixels = [UInt8](repeating: 0, count: w * h)
    let ok = pixels.withUnsafeMutableBytes { buf -> Bool in
        guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return true
    }
    #expect(ok)
    return Double(pixels.reduce(0) { $0 + Int($1) }) / Double(pixels.count)
}
