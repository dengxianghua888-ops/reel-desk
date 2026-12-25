import AVFoundation
import Foundation
import Kernel
@testable import Media
import Testing

extension MediaTests {
    @Suite struct StillExportPlanTests {
        @Test(arguments: [nil, "v1", "a1"] as [String?]) func registeredStill(soundTrack: String?) async throws {
            let dir = try Env.scratch("still-export-plan"), out = dir.appendingPathComponent("out.mov")
            defer { try? FileManager.default.removeItem(at: dir) }
            var doc = Document()
            let image = Asset(id: "image", path: dir.appendingPathComponent("sticker.png").path, bookmark: Data(), size: 1000,
                              modified: 0, fingerprint: "0123456789abcdef",
                              media: .init(duration: second, width: 96, height: 64, frameDuration: 0, variableFrameRate: false,
                                           codec: "png", bitDepth: 8, transfer: "", primaries: "", matrix: "", rotation: 0, hasAudio: false, still: true))
            let picture = CrossfadeTests.clip("sticker", "image", 0, 1, at: 0)
            try Diff(addedAssets: [image], addedTrack: "v1", added: [Placed(track: "v1", clip: picture)]).apply(to: &doc)
            let composition = AVMutableComposition()
            var segments = [ComposedTimeline.Segment(track: "v1", clip: "sticker", asset: "image", start: 0, end: second, sourceIn: 0)]
            if let soundTrack {
                var tone = CrossfadeTests.asset("tone", seconds: 3)
                tone.path = try await Sample.tone.url().path
                let clip = CrossfadeTests.clip("sound", "tone", 0.5, 1.5, at: 1, fade: 0.4)
                try Diff(addedAssets: [tone], addedTrack: soundTrack == "v1" ? nil : soundTrack,
                         added: [Placed(track: soundTrack, clip: clip)]).apply(to: &doc)
                _ = try #require(composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid))
                segments.append(.init(track: soundTrack, clip: clip.id, asset: tone.id, start: clip.start, end: clip.end, sourceIn: clip.sourceIn))
            }
            let layout = RenderLayout(composed: true, canvas: doc.renderCanvas)
            let timeline = ComposedTimeline(composition: composition, audioMix: nil, videoComposition: nil, renderSize: layout.renderSize,
                                            duration: segments.last!.end, segments: segments, videoRanges: [], layout: layout)
            var reads: [String] = []
            func source(_ id: String) async throws -> SourceMedia {
                reads.append(id)
                try #require(id == "tone")
                return try await SourceCatalog().source(Sample.tone.url())
            }
            let exporter = Exporter()
            let error = await #expect(throws: MediaError.self) { try await exporter.export(doc, to: out, options: .init(mode: .passthrough)) }
            #expect(error == .unsupported("纯剪切：有静图片段（sticker），要把静图合成到画面") && !FileManager.default.fileExists(atPath: out.path))
            let route = try await ExportPlanner.route(doc, timeline: timeline, options: .init(), source: source)
            guard case .transcode(let spec?, let why, _) = route else { Issue.record("静图没有走画面重编码"); return }
            #expect(spec.grid == layout.frameDuration && why?.contains("静图") == true && reads.isEmpty)
            let pcm = try await exporter.audioSpec(timeline, in: doc, source: source)
            let pieces = try await exporter.audioPlan(doc, spec: pcm, source: source).flatMap { $0 }
            #expect(reads == (soundTrack == nil ? [] : ["tone", "tone"]))
            let starts: [Int64] = soundTrack == nil ? [] : (soundTrack == "v1" ? [38400, 48000] : [48000])
            #expect(pieces.map(\.start) == starts && pieces.last?.end == (soundTrack == nil ? nil : 96000))
            if soundTrack == "v1" { #expect(abs((pieces.first?.volume.gain(at: 48000) ?? 0) - Float(0.5).squareRoot()) < 1e-6) }
        }
    }
}
