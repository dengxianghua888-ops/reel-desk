// 探测：字段对得上样片的真实属性。
import Foundation
import Kernel
import Media
import Testing

extension MediaTests {
    @Suite struct ProbeTests {
        @Test func fourKHEVCVariableFrameRate() async throws {
            let f = try await MediaProbe.probe(Sample.fourK)
            #expect(f.duration == 8 * second)
            #expect(f.fileSize == 24_197_929)
            let v = try #require(f.video)
            #expect(v.width == 3840 && v.height == 2160 && v.rotation == 0)
            #expect(v.codec == "hvc1")
            #expect(v.bitDepth == 10)
            #expect(v.variableFrameRate)
            #expect(abs(v.nominalFrameRate - 30.03) < 0.01)
            #expect(v.matrix == "ITU_R_2020")
            #expect(v.transferFunction == nil && v.colorPrimaries == nil)   // 这条样片只标了矩阵（见验证二量四）
            #expect(!v.isHDR)
            let a = try #require(f.audio)
            #expect(a.channels == 1 && a.sampleRate == 48000 && a.codec == "aac ")
        }

        @Test func rotatedH264WithStereo() async throws {
            let f = try await MediaProbe.probe(try await Sample.rotated.url())
            #expect(f.duration == 2 * second)
            let v = try #require(f.video)
            #expect(v.codec == "avc1" && v.bitDepth == 8)
            #expect(v.width == 640 && v.height == 360)
            #expect(v.rotation == 270)   // ffmpeg 的 display_rotation 90 是逆时针，这里报顺时针
            #expect(v.displayWidth == 360 && v.displayHeight == 640)
            #expect(!v.variableFrameRate && v.nominalFrameRate == 30)
            #expect(f.audio == MediaFacts.Audio(channels: 2, sampleRate: 44100, codec: "aac "))
        }

        @Test func hlgTagsAndNoAudio() async throws {
            let f = try await MediaProbe.probe(try await Sample.hlg.url())
            let v = try #require(f.video)
            #expect(v.codec == "hvc1" && v.bitDepth == 10)
            #expect(v.transferFunction == "ITU_R_2100_HLG")
            #expect(v.colorPrimaries == "ITU_R_2020" && v.matrix == "ITU_R_2020")
            #expect(v.isHDR)
            #expect(!f.hasAudio)
            #expect(f.duration == second)
        }

        @Test func variableFrameRateFromGeneratedSample() async throws {
            let f = try await MediaProbe.probe(try await Sample.edit.url())
            #expect(f.video?.variableFrameRate == true)
            #expect(f.video?.codec == "avc1")
        }

        @Test func missingAndNonMediaFilesFail() async throws {
            let dir = try Env.scratch("probe")
            await #expect(throws: MediaError.self) { try await MediaProbe.probe(dir.appendingPathComponent("没有.mov")) }
            let text = dir.appendingPathComponent("a.txt")
            try Data("不是视频".utf8).write(to: text)
            await #expect(throws: MediaError.self) { try await MediaProbe.probe(text) }
        }

        @Test func factsRoundTripAsJSON() throws {
            let f = MediaFacts(duration: 5 * second, fileSize: 10,
                               video: .init(width: 1920, height: 1080, rotation: 90, nominalFrameRate: 29.97, variableFrameRate: false,
                                            codec: "hvc1", bitDepth: 10, transferFunction: "ITU_R_2100_HLG",
                                            colorPrimaries: "ITU_R_2020", matrix: "ITU_R_2020"),
                               audio: nil)
            let back = try JSONDecoder().decode(MediaFacts.self, from: JSONEncoder().encode(f))
            #expect(back == f)
            #expect(back.video?.displayWidth == 1080)
        }
    }
}
