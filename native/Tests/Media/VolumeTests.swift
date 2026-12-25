// 音量和混音：导出自己混（每条轨逐片段从源片读、乘音量、逐样本相加），同一棵树导两次交给写入端的 PCM 逐字节一样；
// 空档后片段的第一个采样落在时间线上该在的位置；预览的处理插头和导出乘的是同一个倍数。
// 逐包验收会用公开导出完整重编码三秒画面两次，这一项在机器忙时会超过 5 秒。
import AVFoundation
import Foundation
import Kernel
@testable import Media
import Testing

extension MediaTests {
    @Suite(.serialized) struct VolumeTests {
        /// 三条轨：48k AAC、48k 的 WAV、44.1k 双声道 AAC（变频、混成单声道），后两条的片段都在空档后面（以前走系统混音
        /// 读出口，这样的树导两次不逐样本一样；单轨的系统读出口也会差几个最低位）：导两次，交给写入端的 PCM 逐字节一样。
        @Test func mixIsTheSameEveryTime() async throws {
            let assets = ["e": try await Sample.edit.url(), "t": try await Sample.tone.url(), "r": try await Sample.rotated.url()]
            let doc = try await document([("v1", "a", "e", 0, 1, 0), ("a2", "b", "t", 0.4, 1.4, 1.5), ("v3", "c", "r", 0.5, 1.5, 2)],
                                         assets: assets)
            let first = try await Self.pcm(doc), again = try await Self.pcm(doc)
            #expect(first.count == 144_000 * 4, "3 秒 48k 单声道浮点，实际 \(first.count) 字节")
            let a = Self.floats(first), b = Self.floats(again)
            let diff = a.indices.filter { $0 < b.count && a[$0] != b[$0] }
            #expect(first == again, "两次导出的 PCM 有 \(diff.count) 个采样不一样，从第 \(diff.first ?? -1) 个起")
        }

        /// ③ 的成片验收只比较 AAC 包。VideoToolbox 硬件重编码的 HEVC 包和容器的创建时间可以变化。
        @Test func consecutiveExportsHaveIdenticalAACPackets() async throws {
            let dir = try Env.scratch("export-repeat")
            let wav = dir.appendingPathComponent("tone.wav")
            let aac = dir.appendingPathComponent("stereo.m4a")
            try Self.writeTone(to: wav, format: kAudioFormatLinearPCM, rate: 48000, channels: 1)
            try Self.writeTone(to: aac, format: kAudioFormatMPEG4AAC, rate: 44100, channels: 2)
            let doc = try await document([("v1", "a", "e", 0, 1, 0), ("a2", "b", "t", 0.4, 1.4, 1.5), ("a3", "c", "r", 0.5, 1.5, 2)],
                                         assets: ["e": Sample.fourK, "t": wav, "r": aac])
            let firstURL = dir.appendingPathComponent("first.mov")
            let secondURL = dir.appendingPathComponent("second.mov")
            let exporter = Exporter()
            _ = try await exporter.export(doc, to: firstURL)
            _ = try await exporter.export(doc, to: secondURL)

            let first = try await Self.aacPackets(firstURL)
            let second = try await Self.aacPackets(secondURL)
            try #require(!first.isEmpty, "导出的 AAC 音轨应有压缩包")
            try #require(first.count == second.count, "两次导出的 AAC 包数应一致")
            for (index, pair) in zip(first, second).enumerated() {
                let (a, b) = pair
                #expect(a.bytes == b.bytes, "AAC 第 \(index) 包的字节应一致")
                #expect(a.pts == b.pts, "AAC 第 \(index) 包的显示时间戳应一致")
                #expect(a.dts == b.dts, "AAC 第 \(index) 包的解码时间戳应一致")
            }
            print("音量：连续两次导出，\(first.count) 个 AAC 包的字节和时间戳逐包比较")
        }

        static func aacPackets(_ url: URL) async throws -> [(bytes: [UInt8], pts: CMTime, dts: CMTime)] {
            let asset = AVURLAsset(url: url)
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            try #require(tracks.count == 1)
            let track = tracks[0]
            let format = try #require(try await track.load(.formatDescriptions).first)
            try #require(CMFormatDescriptionGetMediaSubType(format) == kAudioFormatMPEG4AAC)
            let reader = try AVAssetReader(asset: asset)
            let provider = reader.outputProvider(for: AVAssetReaderTrackOutput(track: track, outputSettings: nil))
            try reader.start()
            defer { reader.cancelReading() }
            var packets: [(bytes: [UInt8], pts: CMTime, dts: CMTime)] = []
            while let sample = try await provider.next() {
                try sample.withUnsafeSampleBuffer { buffer in
                    let count = CMSampleBufferGetNumSamples(buffer)
                    guard count > 0 else { return }
                    let data = try #require(CMSampleBufferGetDataBuffer(buffer))
                    var descriptions: UnsafePointer<AudioStreamPacketDescription>?
                    let status = CMSampleBufferGetAudioStreamPacketDescriptionsPtr(buffer, packetDescriptionsPointerOut: &descriptions,
                                                                                   sizeOut: nil)
                    try #require(status == noErr)
                    let descriptionsPtr = try #require(descriptions)
                    for index in 0..<count {
                        let packet = descriptionsPtr[index]
                        try #require(packet.mDataByteSize > 0)
                        var bytes = [UInt8](repeating: 0, count: Int(packet.mDataByteSize))
                        let copyStatus = CMBlockBufferCopyDataBytes(data, atOffset: Int(packet.mStartOffset),
                                                                   dataLength: bytes.count, destination: &bytes)
                        try #require(copyStatus == noErr)
                        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .invalid, decodeTimeStamp: .invalid)
                        let timingStatus = CMSampleBufferGetSampleTimingInfo(buffer, at: index, timingInfoOut: &timing)
                        try #require(timingStatus == noErr && timing.presentationTimeStamp.isNumeric)
                        packets.append((bytes, timing.presentationTimeStamp, timing.decodeTimeStamp))
                    }
                }
            }
            return packets
        }

        /// 定长压缩包可以省略包描述。A-law 和 μ-law 用 PCM 缓冲，IMA4 用压缩缓冲。
        @Test(arguments: [kAudioFormatULaw, kAudioFormatALaw, kAudioFormatAppleIMA4])
        func exportsFixedSizeCompressedPackets(_ format: AudioFormatID) async throws {
            let dir = try Env.scratch("export-fixed-packets")
            let source = dir.appendingPathComponent(format == kAudioFormatAppleIMA4 ? "tone.caf" : "tone.wav")
            try Self.writeTone(to: source, format: format, rate: 8000, channels: 1)
            let doc = try await document([("a1", "a", "t", 0.25, 0.75, 0)], assets: ["t": source])
            let output = dir.appendingPathComponent("export.mov")
            let result = try await Exporter().export(doc, to: output, options: ExportOptions(audioBitRate: 24_000))
            #expect(result.audioSamples == 4000)
            let decoded = try await Self.systemDecode(output, from: 0.1, to: 0.4, rate: 8000).pcm
            #expect(decoded.contains { abs($0) > 0.1 }, "导出的定长压缩素材应有声音")
        }

        static func writeTone(to url: URL, format: AudioFormatID, rate: Double, channels: AVAudioChannelCount) throws {
            var settings: [String: Any] = [AVFormatIDKey: format, AVSampleRateKey: rate, AVNumberOfChannelsKey: channels]
            if format == kAudioFormatLinearPCM { settings[AVLinearPCMBitDepthKey] = 16 }
            let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            let frames = AVAudioFrameCount(rate * 2)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames))
            buffer.frameLength = frames
            let samples = try #require(buffer.floatChannelData)
            for frame in 0..<Int(frames) {
                let value = Float(0.25 * sin(2 * .pi * 330 * Double(frame) / rate))
                for channel in 0..<Int(channels) { samples[channel][frame] = value }
            }
            try file.write(from: buffer)
            file.close()
        }

        /// 自己解的和系统解的对得上：48k AAC 片段放在空档后，逐样本对位（±0）、值差不过 1e-6；44.1k 双声道 AAC 变频进
        /// 48k 单声道时间线，拟合 330 Hz 正弦，相位偏差不到半个采样、幅度和系统解的差不到 1%；解到源片尾停得和系统一样。
        @Test func decodedLikeTheSystemAndOnTheSample() async throws {
            let edit = try await Sample.edit.url(), rotated = try await Sample.rotated.url()
            let doc = try await document([("v1", "a", "e", 0.5, 1.5, 0.25), ("v2", "r", "r", 0.5, 1.5, 1.5)],
                                         assets: ["e": edit, "r": rotated])
            let out = Self.floats(try await Self.pcm(doc))
            // 系统读出口从同一处（片段入点前 0.2 秒）开读：PNS 这类带随机数的编码段，从哪儿开解会影响解出来的噪声。
            let reference = try await Self.systemDecode(edit, from: 0.3, to: 1.6).pcm
            try #require(out.count == 120_000 && reference.count >= 57_600)
            let worst = (0..<48000).map { abs(out[12000 + $0] - reference[9600 + $0]) }.max() ?? 1
            print("音量：自己解的 AAC 和系统解的最大差 \(worst)")
            #expect(worst <= 1e-6, "48k AAC 和系统解的最大差 \(worst)")
            // 片段 r 在时间线 1.5–2.5 秒，源片 0.5 秒起：第 n 个采样是 sin(2π·330·(n / 48000 − 1))。量 1.6–2.4 秒；
            // 幅度（两个声道混成一个）和系统解的比。
            let fit = fitSine(out[76800..<115_200], t0: 76800.0 / 48000 - 1, hz: 330)
            let system = fitSine((try await Self.systemDecode(rotated, from: 0.3, to: 1.6).pcm)[14400..<52800], t0: 0.6, hz: 330)
            let shift = atan2(fit.1, fit.0) / (2 * .pi * 330) * 48000
            let gain = hypot(fit.0, fit.1) / hypot(system.0, system.1)
            print("音量：44.1k 双声道变频进 48k 单声道，相位折合 \(shift) 个采样，幅度是系统解的 \(gain) 倍")
            #expect(abs(shift) < 0.5, "44.1k 的片段差了 \(shift) 个采样")
            #expect(abs(gain - 1) < 0.01, "混成单声道的幅度是系统解的 \(gain) 倍")
            // 解到源片尾：最后一个包凑整补的帧裁掉，停得和系统读出口一样（2 秒，不是凑整的 2.0201 秒）。
            let asset = AVURLAsset(url: rotated)
            let decoder = try await AudioDecoder(try #require(try await asset.loadTracks(withMediaType: .audio).first), of: asset,
                                                 from: 1.5, to: 3, spec: PCMSpec(rate: 44100, channels: 2))
            var last = 0.0
            while let b = try await decoder.next() { last = b.time + Double(b.frames) / 44100 }
            let end = try await Self.systemDecode(rotated, from: 1.5, to: 3, rate: 44100, channels: 2).end
            #expect(abs(last - end) * 44100 < 0.5, "解到 \(last) 秒停，系统读出口到 \(end) 秒")
        }

        /// 源片 tone 第 24000 个采样起才有声音。a2 的片段放在 1.5 秒（前面是空档），从源片 0.4 秒起：它第一个不为 0 的
        /// 采样正好是时间线第 76800 个（1.6 秒），音量 2000 逐样本乘 2。a1 原样；a3 叠在 0.2–0.3 秒、音量 500，逐样本加上去。
        @Test func pieceAfterAGapLandsOnTheSample() async throws {
            let tone = try await Sample.tone.url()
            let y = Clip(id: "y", asset: "t", sourceIn: ticks(0.4), sourceOut: ticks(1.4), start: ticks(1.5), volume: 2000)
            let z = Clip(id: "z", asset: "t", sourceIn: ticks(0.5), sourceOut: ticks(0.6), start: ticks(0.2), volume: 500)
            let doc = try await document([("a1", "x", "t", 0.5, 1.5, 0)], assets: ["t": tone], titles: [("a2", y), ("a3", z)])
            let out = Self.floats(try await Self.pcm(doc))
            let src = try await decodeAudio(AVURLAsset(url: tone), mix: nil, start: 0, end: 3)
            try #require(out.count == 120_000 && src.count >= 144_000 && src[23999] == 0 && src[24000] == 0.25)
            let x = (0..<48000).filter { i in out[i] != src[24000 + i] + ((9600..<14400).contains(i) ? src[14400 + i] * 0.5 : 0) }
            #expect(x.isEmpty, "a1 加 a3 对不上的采样 \(x.count) 个，第一个在 \(x.first ?? -1)")
            let first = out[48000...].firstIndex { $0 != 0 }
            #expect(first == 76800, "空档后第一个有声音的采样在 \(first ?? -1)，应在 76800")
            let y2 = (76800..<120_000).filter { out[$0] != 2 * src[$0 - 52800] }
            #expect(y2.isEmpty, "a2 乘 2 对不上的采样 \(y2.count) 个")
        }

        /// 预览给调过音量的轨挂处理插头：音量关键帧 0 → 2000 的片段，经音频混合读出来，每 50 毫秒的响度和不调音量时比，
        /// 等于这段的倍数 2t（差 2% 以内）；导出的也一样。没调过音量的时间线没有音频混合。
        @Test func previewTapUsesTheSameGain() async throws {
            let edit = try await Sample.edit.url()
            let plain = try await CompositionBuilder().build(try await document([("v1", "a", "e", 0.5, 1.5, 0)], assets: ["e": edit]))
            #expect(plain.audioMix == nil)
            var keys = KeyframeSet()
            keys[.volume] = [Keyframe(t: ticks(0.5), v: 0), Keyframe(t: ticks(1.5), v: 2000)]
            let doc = try await document([], assets: ["e": edit], titles: [("v1", Clip(id: "a", asset: "e", sourceIn: ticks(0.5),
                                                                                         sourceOut: ticks(1.5), start: 0, keys: keys))])
            let tl = try await CompositionBuilder().build(doc)
            let base = try await decodeAudio(plain.composition, mix: nil, start: 0, end: 1)
            let tapped = try await decodeAudio(tl.composition, mix: tl.audioMix, start: 0, end: 1)
            let exported = Self.floats(try await Self.pcm(doc))
            func rms(_ x: ArraySlice<Float>) -> Double { (x.reduce(0) { $0 + Double($1 * $1) } / Double(x.count)).squareRoot() }
            for w in stride(from: 2400, to: 45600, by: 2400) {
                let want = ((w..<w + 2400).reduce(0.0) { $0 + pow(2 * Double($1) / 48000, 2) } / 2400).squareRoot()
                let preview = rms(tapped[w..<w + 2400]) / rms(base[w..<w + 2400])
                let export = rms(exported[w..<w + 2400]) / rms(base[w..<w + 2400])
                #expect(abs(preview - want) < 0.02 * want + 0.005, "\(w)：预览 \(preview)，该是 \(want)")
                #expect(abs(export - want) < 0.02 * want + 0.005, "\(w)：导出 \(export)，该是 \(want)")
            }
        }

        /// 导出交给写入端的 PCM（不编码）。
        static func pcm(_ doc: Document) async throws -> [UInt8] {
            let builder = CompositionBuilder(), exporter = Exporter()
            let tl = try await builder.build(doc)
            let source: (String) async throws -> SourceMedia = { try await builder.locator.source($0, in: doc) }
            let spec = try #require(try await exporter.audioSpec(tl, in: doc, source: source))
            let sink = PCMSink()
            _ = try await feedAudio(tl, plan: try await exporter.audioPlan(doc, spec: spec, source: source), spec: spec,
                                    into: sink, progress: nil)
            return sink.bytes
        }

        /// 系统读出口直接要 PCM（32 位浮点交错）解出源片 [from, to) 秒：对照用。返回采样和最后一个采样之后的时间。
        static func systemDecode(_ url: URL, from: Double, to: Double, rate: Double = 48000,
                                 channels: Int = 1) async throws -> (pcm: [Float], end: Double) {
            let asset = AVURLAsset(url: url)
            let reader = try AVAssetReader(asset: asset)
            reader.timeRange = CMTimeRange(start: CMTime(seconds: from, preferredTimescale: 48000), end: CMTime(seconds: to, preferredTimescale: 48000))
            let settings: [String: any Sendable] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: channels,
                                                    AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
                                                    AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false]
            let track = try #require(try await asset.loadTracks(withMediaType: .audio).first)
            let provider = reader.outputProvider(for: AVAssetReaderTrackOutput(track: track, outputSettings: settings))
            try reader.start()
            let sink = PCMSink()
            var end = 0.0
            while let s = try await provider.next() {
                end = s.presentationTimeStamp.seconds + Double(s.withUnsafeSampleBuffer { CMSampleBufferGetNumSamples($0) }) / rate
                try await sink.append(s)
            }
            return (floats(sink.bytes), end)
        }

        static func floats(_ bytes: [UInt8]) -> [Float] {
            bytes.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        }
    }
}

/// 收下写入端会拿到的 PCM 字节。
final class PCMSink: SampleSink {
    private(set) var bytes: [UInt8] = []

    nonisolated(nonsending) func append(_ sampleBuffer: ReadySample) async throws {
        sampleBuffer.withUnsafeSampleBuffer { sb in
            guard let block = CMSampleBufferGetDataBuffer(sb) else { return }
            var chunk = [UInt8](repeating: 0, count: CMBlockBufferGetDataLength(block))
            chunk.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!) }
            bytes += chunk
        }
    }

    func finish() {}
}
