// 探测结果转内核的媒体属性（MediaInfo），和登记素材的命令走得通。
import Foundation
import Kernel
import Media
import Testing

extension MediaTests {
    @Suite struct ImportFactsTests {
        func facts(fps: Double = 30, video: Bool = true, transfer: String? = nil) -> MediaFacts {
            MediaFacts(duration: 5 * second, fileSize: 1,
                       video: video ? .init(width: 1920, height: 1080, rotation: 90, nominalFrameRate: fps, variableFrameRate: false,
                                            codec: "avc1", bitDepth: 8, transferFunction: transfer, colorPrimaries: nil,
                                            matrix: nil) : nil,
                       audio: .init(channels: 2, sampleRate: 48000, codec: "aac "))
        }

        @Test func frameDurationIsWholeFlicks() {
            func fd(_ fps: Double) -> Ticks { MediaInfo(facts(fps: fps)).frameDuration }
            #expect(fd(24000.0 / 1001) == 29_429_400)
            #expect(fd(23.976025) == 29_429_400)   // 系统给的标称帧率带尾数
            #expect(fd(30000.0 / 1001) == 23_543_520)
            #expect(fd(29.97) == 23_543_520)
            #expect(fd(60000.0 / 1001) == 11_771_760)
            #expect(fd(25) == 28_224_000)
            #expect(fd(30) == 23_520_000)
            #expect(fd(60) == 11_760_000)
            #expect(fd(30.03) == 23_496_503)   // 变帧素材的平均帧率，照它四舍五入
            #expect(fd(0) == 0)
        }

        @Test func audioOnlyAndUnknownTags() {
            let audio = MediaInfo(facts(video: false))
            #expect(audio.width == 0 && audio.height == 0 && audio.frameDuration == 0 && audio.rotation == 0)
            #expect(audio.codec == "aac " && audio.bitDepth == 0 && audio.hasAudio && !audio.variableFrameRate)
            #expect(audio.transfer == "" && audio.primaries == "" && audio.matrix == "")
            let odd = MediaInfo(facts(transfer: "Something_New"))
            #expect(odd.transfer == "Something_New" && odd.rotation == 90 && odd.width == 1920)
        }

        @Test func realSamples() async throws {
            let fourK = try await MediaProbe.probe(Sample.fourK)
            let k = MediaInfo(fourK)
            #expect(k.duration == 8 * second && k.width == 3840 && k.height == 2160 && k.rotation == 0)
            #expect(k.codec == "hvc1" && k.bitDepth == 10 && k.variableFrameRate && k.hasAudio)
            #expect(k.transfer == "" && k.primaries == "" && k.matrix == "BT.2020-NCL")   // 这条样片只标了矩阵
            #expect(k.frameDuration == Ticks((Double(second) / fourK.video!.nominalFrameRate).rounded()))
            let hlg = MediaInfo(try await MediaProbe.probe(try await Sample.hlg.url()))
            #expect(hlg.transfer == "HLG" && hlg.primaries == "BT.2020" && hlg.matrix == "BT.2020-NCL" && !hlg.hasAudio)
            let rotated = MediaInfo(try await MediaProbe.probe(try await Sample.rotated.url()))
            #expect(rotated.rotation == 270 && rotated.width == 640 && rotated.height == 360)
            #expect(rotated.frameDuration == 23_520_000 && !rotated.variableFrameRate)
        }

        /// 便利函数拼出的命令内核收得下：素材登记进文档，身份和媒体属性都对，原片没被改。
        @Test func importAssetCommandIsAccepted() async throws {
            let dir = try Env.scratch("import")
            defer { try? FileManager.default.removeItem(at: dir) }
            let before = try FileManager.default.attributesOfItem(atPath: Sample.fourK.path)[.modificationDate] as? Date
            let engine = try Engine.open(dir.appendingPathComponent("project.db").path)
            _ = try await engine.perform(try await MediaProbe.importAsset(id: "k", path: Sample.fourK.path), actor: "media-tests")
            let clip = Clip(id: "c", asset: "k", sourceIn: 0, sourceOut: 8 * second, start: 0)
            _ = try await engine.perform(InsertClip(track: "v1", clip: clip), actor: "media-tests")
            let asset = try #require(await engine.document().assets["k"])
            await engine.close()
            #expect(asset.path == Sample.fourK.path && asset.size == 24_197_929 && !asset.fingerprint.isEmpty)
            #expect(asset.media == MediaInfo(try await MediaProbe.probe(Sample.fourK)))
            #expect(try FileManager.default.attributesOfItem(atPath: Sample.fourK.path)[.modificationDate] as? Date == before)
            let text = dir.appendingPathComponent("a.txt")
            try Data("不是视频".utf8).write(to: text)
            await #expect(throws: MediaError.self) { try await MediaProbe.importAsset(id: "t", path: text.path) }
        }
    }
}
