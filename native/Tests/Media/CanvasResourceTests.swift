import AVFoundation
import Foundation
@testable import Media
import Testing

extension MediaTests {
    @Suite struct CanvasResourceTests {
        @Test(arguments: [CMTime(value: 1001, timescale: 30000), CMTime(value: 75001, timescale: 30000)])
        func installedFrameSpansRequestedDuration(_ duration: CMTime) async throws {
            let composition = AVMutableComposition()
            let track = try #require(composition.addMutableTrack(withMediaType: .video,
                                                                preferredTrackID: kCMPersistentTrackID_Invalid))
            try await CanvasFiller.lay(track, until: duration, catalog: SourceCatalog())
            let segments = try await track.load(.segments)
            #expect(segments.count == 1)
            let segment = try #require(segments.first as? AVCompositionTrackSegment)
            let second = CMTimeRange(start: .zero, duration: CMTime(value: 1, timescale: 1))
            #expect(segment.timeMapping.source == second)
            #expect(segment.timeMapping.target == CMTimeRange(start: .zero, duration: duration))
            #expect(composition.duration == duration)
            let url = try #require(segment.sourceURL)
            let asset = AVURLAsset(url: url)
            let tracks = try await asset.load(.tracks)
            #expect(tracks.count == 1)
            let video = try #require(tracks.first)
            #expect(video.mediaType == .video)
            let frames = try #require(try await SampleTable.load(video)).frames
            #expect(frames.count == 1)
            let frame = try #require(frames.first)
            #expect(frame.sync && frame.pts == .zero && frame.duration == second.duration)
        }

        @Test func missingAndWrongMovieAreRejected() throws {
            let root = try Env.scratch("canvas-resource")
            let media = root.appendingPathComponent("Media", isDirectory: true)
            try FileManager.default.createDirectory(at: media, withIntermediateDirectories: false)
            #expect(throws: MediaError.self) { try CanvasFiller.movieURL(in: root) }
            let wrong = media.appendingPathComponent("canvas-black-1.mov")
            try Data(repeating: 0, count: 777).write(to: wrong, options: .withoutOverwriting)
            #expect(throws: MediaError.self) { try CanvasFiller.movieURL(in: root) }
        }
    }
}
