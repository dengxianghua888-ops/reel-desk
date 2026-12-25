import Agent
import Foundation
@testable import Kernel
import Testing

@Suite struct StyleCardTests {
    private let rate = FrameDuration(value: 1001, timescale: 30_000)
    private let trial = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1))

    private func fixture(mediaPath: String, length: Ticks, audio: Bool = true, video: Bool = true,
                         start: Ticks = 0) -> (ImportAsset, InsertClip, SetCanvas) {
        let media = MediaInfo(duration: 4 * second, width: video ? 1920 : 0, height: video ? 1080 : 0,
                              frameDuration: video ? second / 25 : 0, variableFrameRate: false, codec: "",
                              bitDepth: 8, transfer: "", primaries: "", matrix: "", rotation: 0, hasAudio: audio)
        let asset = Asset(id: "a", path: mediaPath, bookmark: Data(), size: 1, modified: 0,
                          fingerprint: "0000000000000000", media: media)
        let insert = InsertClip(track: "video", clip: Clip(id: "speech", asset: asset.id, sourceIn: 0,
                                                          sourceOut: length, start: start))
        return (ImportAsset(asset: asset), insert, SetCanvas(width: 640, height: 480, frameDuration: rate))
    }

    private func document(length: Ticks, audio: Bool = true, video: Bool = true, start: Ticks = 0) throws -> Document {
        let (register, insert, canvas) = fixture(mediaPath: try scratchDirectory() + "/absent.mov",
                                                length: length, audio: audio, video: video, start: start)
        var doc = Document()
        _ = try canvas.apply(to: &doc)
        _ = try register.apply(to: &doc)
        _ = try insert.apply(to: &doc)
        return doc
    }

    private func plan(_ doc: Document, clip: String = "speech", title: String = "  本期重点  ") throws -> StyleCardPlan {
        try StyleCardPlan.make(card: .verticalSpeech(), clipID: clip, title: title, document: doc, trialID: trial)
    }

    @Test func plansThreeCommandsWithoutOpeningMedia() throws {
        let frame = rate.ticks
        let doc = try document(length: frame * 35 + 7, start: frame * 10 + 2)
        let asset = try #require(doc.assets["a"])
        #expect(!FileManager.default.fileExists(atPath: asset.path))
        let result = try plan(doc)
        try #require(result.commands.map(\.name) == ["set_canvas", "add_text", "set_volume"])
        let canvas = try JSONDecoder().decode(SetCanvas.self, from: result.commands[0].params)
        let title = try JSONDecoder().decode(AddText.self, from: result.commands[1].params)
        let volume = try JSONDecoder().decode(SetVolume.self, from: result.commands[2].params)
        #expect(canvas.width == 1080 && canvas.height == 1920 && canvas.frameDuration == rate)
        #expect(result.canvasChange == CanvasChange(old: doc.canvas,
                                                   new: Canvas(width: 1080, height: 1920, frameDuration: rate)))
        #expect(title.start == 11 * frame && title.end == 45 * frame)
        #expect(title.end <= (try #require(doc.clip("speech")).clip.end))
        #expect(title.title == Title(text: "本期重点", size: 72) && title.x == 500 && title.y == 240)
        #expect(doc.track(title.track) == nil && title.track != "video")
        #expect(volume.clip == "speech" && volume.volume == 900)
        #expect(result.volumePreservedReason == nil)
        #expect(result.reviewTitle.contains("vertical-speech@1"))
        #expect(try plan(doc).commands.map(\.params) == result.commands.map(\.params))
    }

    @Test func capsLongTitlesAtTwoSecondsAndSkipsUnchangedSteps() throws {
        var doc = try document(length: 4 * second)
        _ = try SetCanvas(width: 1080, height: 1920).apply(to: &doc)
        _ = try SetVolume(clip: "speech", volume: 900).apply(to: &doc)
        let result = try plan(doc)
        try #require(result.commands.map(\.name) == ["add_text"])
        #expect(result.canvasChange == nil)
        let title = try JSONDecoder().decode(AddText.self, from: result.commands[0].params)
        #expect(title.end == (2 * second / rate.ticks) * rate.ticks)
        _ = try title.apply(to: &doc)
        #expect(throws: MethodError.self) { try plan(doc) }
    }

    @Test func preservesVolumeKeyframes() throws {
        var doc = try document(length: second)
        _ = try SetKeyframe(clip: "speech", property: .volume, t: 0, v: 700).apply(to: &doc)
        let result = try plan(doc)
        #expect(result.commands.map(\.name) == ["set_canvas", "add_text"])
        #expect(result.volumePreservedReason?.contains("关键帧") == true)
    }

    @Test func rejectsUnsuitableSelectionAndBlankTitle() throws {
        let silent = try document(length: second, audio: false)
        let audioOnly = try document(length: second, video: false)
        let short = try document(length: rate.ticks - 1)
        var legacy = try document(length: second)
        legacy.canvas = nil
        var empty = try document(length: second)
        // 公共内核命令禁止造空段，直接改测试夹具才能覆盖这道防御。
        empty.tracks[0].clips[0].sourceOut = 0
        let cases: [(Document, String, String, String)] = [
            (silent, "speech", "标题", "音轨"),
            (audioOnly, "speech", "标题", "视频"),
            (short, "speech", "标题", "完整帧"),
            (legacy, "speech", "标题", "帧率"),
            (empty, "speech", "标题", "为空"),
            (silent, "", "标题", "选中"),
            (short, "speech", " \n ", "标题"),
        ]
        for (doc, clip, title, reason) in cases {
            let error = #expect(throws: MethodError.self) { try plan(doc, clip: clip, title: title) }
            #expect(error?.reason.contains(reason) == true)
        }
    }

    @Test func libraryRoundTripAndRejectsCorruptionWithoutOverwriting() throws {
        let root = try scratchDirectory()
        let library = StyleCardLibrary(directory: root, accountName: "private-account")
        let builtin = try StyleCardV1.verticalSpeech()
        #expect(try library.read() == [builtin])
        let custom = StyleCardV1(id: "tutorial", revision: 2, name: "教程开场", summary: "为教程加短标题",
                                 preset: builtin.preset)
        try library.write([builtin, custom])
        #expect(try StyleCardLibrary(directory: root).read() == [builtin, custom])
        let url = URL(fileURLWithPath: root + "/style-cards.json")
        let saved = try Data(contentsOf: url)
        let text = String(decoding: saved, as: UTF8.self)
        let card = String(decoding: try CanonicalJSON.encode(builtin), as: UTF8.self)
        let customCard = String(decoding: try CanonicalJSON.encode(custom), as: UTF8.self)
        let good = #"{"format":"editing-agent/style-cards","version":1,"cards":["# + card + "," + customCard + "]}"
        #expect(try JSONValue.parse(text) == JSONValue.parse(good))
        #expect(throws: MethodError.self) { try library.write([custom, custom]) }
        #expect(try Data(contentsOf: url) == saved)
        let bad = [
            "{bad",
            good.replacingOccurrences(of: #""version":1"#, with: #""version":2"#),
            good.replacingOccurrences(of: #""version":1"#, with: #""version":1,"extra":0"#),
            good.replacingOccurrences(of: #""revision":1"#, with: #""revision":1,"bookmark":"x""#),
            good.replacingOccurrences(of: #""titleSize":72"#, with: #""titleSize":72,"extra":0"#),
            good.replacingOccurrences(of: #""x":500"#, with: #""x":500,"extra":0"#),
            good.replacingOccurrences(of: #""titleSize":72"#, with: #""titleSize":72,"titleSize":24"#),
        ]
        for input in bad {
            let bytes = Data(input.utf8)
            try bytes.write(to: url)
            #expect(throws: MethodError.self) { try library.read() }
            #expect(throws: MethodError.self) { try library.write([builtin]) }
            #expect(try Data(contentsOf: url) == bytes)
        }
    }

    @Test func validatesTheSameCardBodyForImport() throws {
        let builtin = try StyleCardV1.verticalSpeech()
        let value = try JSONValue.parse(CanonicalJSON.encode(builtin))
        #expect(try StyleCardV1.decode(value, accountName: "private-account") == builtin)
        for summary in ["/Users/someone/Clip.mov", "工程 %2FUsers%2Fsomeone%2Fclip", "账号 PRIVATE-ACCOUNT",
                        "       ", String(repeating: "示", count: 501)] {
            var fields = try #require(value.objectValue)
            fields["summary"] = .string(summary)
            let error = #expect(throws: MethodError.self) {
                try StyleCardV1.decode(.object(fields), accountName: "private-account")
            }
            #expect(error?.field == "summary")
        }
        for (field, number) in [("canvasWidth", 17), ("canvasHeight", 8194), ("titleSize", 0),
                                ("titleDurationTicks", 0), ("volumePermille", 4001)] {
            var fields = try #require(value.objectValue)
            var preset = try #require(value["preset"]?.objectValue)
            preset[field] = .int(Int64(number))
            fields["preset"] = .object(preset)
            #expect(throws: MethodError.self) { try StyleCardV1.decode(.object(fields)) }
        }
    }

    @Test func writesDraftForManualReviewThenAdoptsAndUndoesInOneStep() async throws {
        let root = try scratchDirectory()
        let engine = try Engine.open(root + "/p.sqlite")
        let (register, insert, canvas) = fixture(mediaPath: root + "/absent.mov", length: rate.ticks * 30)
        _ = try await engine.perform(canvas, actor: "user")
        _ = try await engine.perform(register, actor: "user")
        _ = try await engine.perform(insert, actor: "user")
        let outdated = await engine.projectBasis
        _ = try await engine.setAutoAdopt(true, actor: "user")
        let base = await engine.currentState()
        let result = try plan(base.document)
        let actor = "style-trial:" + trial.uuidString
        #expect(try await engine.performInDraft(result.commands, actor: actor, basis: outdated) == nil)
        #expect(await engine.openDraft(of: actor) == nil)
        let receipt = try #require(await engine.performInDraft(result.commands, actor: actor, basis: base.basis))
        #expect(receipt.steps == 3)
        let draft = try #require(await engine.draft(receipt.draft))
        let round = try await engine.submitForReview(roundID: trial.uuidString, baselineSeq: base.seq,
                                                      candidates: [(draft.reviewReference, result.reviewTitle)],
                                                      policy: .manualOnly)
        #expect(round.state == .pending)
        #expect(await engine.lastSeq == base.seq)
        #expect(await engine.document() == base.document)

        let outcome = try await engine.chooseReviewDraft(roundID: round.roundID, draft: draft.reviewReference, actor: "user")
        guard case .adopted = outcome else { Issue.record("人工采用失败"); return }
        let current = await engine.document()
        #expect(await engine.lastSeq == base.seq + 1)
        #expect(current.canvas == result.canvasChange?.new)
        #expect(current.clip("speech")?.clip.volume == 900)
        #expect(current.tracks.count == 2 && current.tracks.last?.clips.first?.title?.text == "本期重点")
        #expect(current.tracks.last?.clips.first?.duration == rate.ticks * 30)
        _ = try #require(await engine.undo(actor: "user"))
        #expect(await engine.document() == base.document)
        await engine.close()
    }
}
