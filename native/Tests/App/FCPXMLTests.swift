import Foundation
import Kernel
import Testing

@Suite struct FCPXMLTests {
    private let frame: Ticks = 23_543_520 // 1001/30000 秒
    private let account = "FCPXML-PRIVATE-ACCOUNT"
    private let bookmark = Data("FCPXML-PRIVATE-BOOKMARK".utf8)
    private let title = "剪辑 & <片段> \"样片\""

    private var privatePath: String { "/Users/\(account)/Private/RawName.mov" }

    private func fixture() throws -> Document {
        var doc = Document()
        var video = eightSeconds
        video.frameDuration = frame
        var audio = video
        (audio.width, audio.height, audio.frameDuration) = (0, 0, 0)
        var lut = audio
        (lut.duration, lut.hasAudio, lut.lut) = (0, false, 17)
        for (id, media) in [(account, video), ("sound", audio), ("lut", lut)] {
            let asset = Asset(id: id, path: privatePath, bookmark: bookmark, size: 42, modified: 9,
                              fingerprint: "private-fingerprint", media: media)
            _ = try ImportAsset(asset: asset).apply(to: &doc)
        }
        var keys = KeyframeSet()
        keys[.volume] = [Keyframe(t: 6 * frame, v: 500)]
        _ = try InsertClip(track: account, clip: Clip(
            id: account, asset: account, sourceIn: 6 * frame, sourceOut: 16 * frame, start: 0,
            transform: Transform(x: 200), volume: 800, keys: keys, grade: Grade(lut: "lut")
        )).apply(to: &doc)
        _ = try InsertClip(track: account, clip: Clip(
            id: "second", asset: account, sourceIn: 31 * frame, sourceOut: 38 * frame, start: 15 * frame
        )).apply(to: &doc)
        _ = try InsertClip(track: "music", clip: Clip(
            id: "music-on-first", asset: "sound", sourceIn: 2 * frame, sourceOut: 4 * frame, start: 3 * frame
        )).apply(to: &doc)
        // 从间隙起播，跨过第二段的入点，再到主视频结束之后。
        _ = try InsertClip(track: "music", clip: Clip(
            id: "music", asset: "sound", sourceIn: 4 * frame, sourceOut: 19 * frame, start: 12 * frame
        )).apply(to: &doc)
        _ = try InsertClip(track: "titles", clip: Clip(
            id: "caption", asset: "", sourceIn: 0, sourceOut: 4 * frame, start: 2 * frame,
            title: Title(text: title, size: 60)
        )).apply(to: &doc)
        _ = try InsertClip(track: "other-sound", clip: Clip(
            id: "excluded", asset: "sound", sourceIn: 0, sourceOut: frame, start: 0
        )).apply(to: &doc)
        return doc
    }

    private func attr(_ node: XMLNode, _ name: String) throws -> String {
        try #require((node as? XMLElement)?.attribute(forName: name)?.stringValue)
    }

    // 独立读回：把 XML 的分数秒换成帧数，分数必须恰好是项目帧格的一点。
    private func frames(_ node: XMLNode, _ name: String) throws -> Int64 {
        let text = try attr(node, name)
        let parts = text.dropLast().split(separator: "/").compactMap { Int64($0) }
        try #require(text.last == "s" && (1...2).contains(parts.count))
        let n = parts[0] * 30_000, d = (parts.count == 2 ? parts[1] : 1) * 1001
        try #require(d > 0 && n % d == 0)
        return n / d
    }

    @Test func roundTripReadsFrameCountsAndReferences() async throws {
        let url = try scratchDir().appendingPathComponent("timeline.fcpxml")
        let result = try await FCPXML.write(try fixture(), title: title, to: url)
        let data = try Data(contentsOf: url)
        let xml = try XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever])
        let root = try #require(xml.rootElement())
        #expect(try attr(root, "version") == "1.10")
        let project = try #require(try xml.nodes(forXPath: "/fcpxml/project").first)
        #expect(try attr(project, "name") == title)
        let sequence = try #require(try project.nodes(forXPath: "sequence").first)
        #expect(try frames(sequence, "duration") == 27)
        let formats = try xml.nodes(forXPath: "/fcpxml/resources/format")
        let sequenceFormat = try attr(sequence, "format")
        let format = try #require(try formats.first { try attr($0, "id") == sequenceFormat })
        #expect(try frames(format, "frameDuration") == 1)
        let spine = try sequence.nodes(forXPath: "spine/*")
        #expect(spine.map(\.name) == ["asset-clip", "gap", "asset-clip", "gap"])
        try #require(spine.count == 4)
        #expect(try spine.map { try frames($0, "offset") } == [0, 10, 15, 22])
        #expect(try spine.map { try frames($0, "duration") } == [10, 5, 7, 5])
        #expect(try frames(spine[0], "start") == 6)
        #expect(try frames(spine[2], "start") == 31)
        let onFirst = try #require(try spine[0].nodes(forXPath: "asset-clip[@lane='-1']").first)
        let firstAt = try frames(spine[0], "offset") + frames(onFirst, "offset") - frames(spine[0], "start")
        #expect(firstAt == 3)
        #expect(try frames(onFirst, "offset") == 9)
        let connected = try #require(try spine[1].nodes(forXPath: "asset-clip[@lane='-1' and @srcEnable='audio']").first)
        let at = try frames(spine[1], "offset") + frames(connected, "offset") - frames(spine[1], "start")
        #expect(at == 12)
        #expect(try frames(connected, "start") == 4)
        #expect(try frames(connected, "duration") == 15)
        let assets = try xml.nodes(forXPath: "/fcpxml/resources/asset")
        #expect(assets.count == 2)
        let ids = try Set(assets.map { try attr($0, "id") })
        let source = try attr(spine[0], "ref")
        let sound = try attr(connected, "ref")
        #expect(try attr(spine[2], "ref") == source)
        #expect(try attr(onFirst, "ref") == sound)
        #expect(source != sound && ids == [source, sound])
        let original = try #require(try assets.first { try attr($0, "id") == source })
        #expect(try attr(original, "hasAudio") == "1")
        #expect(try attr(original, "hasVideo") == "1")
        #expect(try attr(spine[0], "srcEnable") == "all")
        let placements = result.losses.filter { $0.feature == .placeholderMedia }
        #expect(Set(placements.compactMap(\.mediaRef)) == ids)
        let urls = try xml.nodes(forXPath: "/fcpxml/resources/asset/media-rep").map { try attr($0, "src") }
        #expect(urls.count == 2 && urls.allSatisfy { $0.hasPrefix("file:///__editing_agent_media__/") })

        let losses = result.losses
        #expect(losses.filter { $0.feature == .lut && $0.track == 1 && $0.clip == 1 }.count == 1)
        #expect(Set(losses.map(\.feature).filter {
            [.transform, .volume, .keyframes, .title, .additionalTrack].contains($0)
        }) == [.transform, .volume, .keyframes, .title, .additionalTrack])
        let publicOutput = String(decoding: data, as: UTF8.self)
            + String(decoding: try JSONEncoder().encode(losses), as: UTF8.self)
        for privateText in [privatePath, account, "RawName.mov", bookmark.base64EncodedString(), "private-fingerprint"] {
            #expect(!publicOutput.contains(privateText))
        }
        // 手工 DTD 复核可从同一个真实写出夹具取样。普通快测无外部依赖。
        if let evidence = ProcessInfo.processInfo.environment["FCPXML_TEST_EVIDENCE"] {
            try data.write(to: URL(fileURLWithPath: evidence))
        }
    }

    @Test func privateProjectTitleAndExistingDestinationAreProtected() async throws {
        let doc = try fixture()
        let dir = try scratchDir()
        let url = dir.appendingPathComponent("timeline.fcpxml")
        let result = try await FCPXML.write(doc, title: account, to: url)
        let bytes = try Data(contentsOf: url)
        let xml = try XMLDocument(data: bytes, options: [.nodeLoadExternalEntitiesNever])
        let project = try #require(try xml.nodes(forXPath: "/fcpxml/project").first)
        #expect(try attr(project, "name") != account)
        #expect(result.losses.contains { $0.feature == .projectName })
        let written = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(written == [url.lastPathComponent])
        await #expect(throws: (any Error).self) { try await FCPXML.write(doc, title: "another", to: url) }
        #expect(try Data(contentsOf: url) == bytes)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == written)
    }

    @Test func sharedPublisherCleansPartialAndPreservesLateArrival() throws {
        let dir = try scratchDir()
        let output = dir.appendingPathComponent("timeline.fcpxml")
        let partial = URL(fileURLWithPath: output.path + ".partial")
        let failure = KernelError.io("injected partial write")
        #expect(throws: failure) {
            try AtomicFileExport.write(to: output.path) { staged in
                try Data("half".utf8).write(to: URL(fileURLWithPath: staged))
                #expect(!FileManager.default.fileExists(atPath: output.path))
                throw failure
            }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)

        let newcomer = Data("arrived while exporting".utf8)
        #expect(throws: (any Error).self) {
            try AtomicFileExport.write(to: output.path) { staged in
                try Data("full export".utf8).write(to: URL(fileURLWithPath: staged))
                try newcomer.write(to: output)
            }
        }
        #expect(try Data(contentsOf: output) == newcomer)
        #expect(!FileManager.default.fileExists(atPath: partial.path))
    }
}
