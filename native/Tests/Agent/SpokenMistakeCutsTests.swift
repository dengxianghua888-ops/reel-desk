// 真口播上按词删（S11）：乙片（TTS 念的 3 分钟稿子，带 4 处口误，C-1211-17 的样片）用 worker 转出的格式 3 文字稿，
// 换成毫秒存成夹具 Fixtures/B-speech.json（词、可靠性、静音、没被词盖住的说话）。口误的真起止来自生成样片时的
// 拼接记录。核对：4 处都能删，每刀把整个口误删干净，前后留下的话一点不碰。帧格按 30 帧。
// 标记约定的快测逐段调用 delete_words，每个通过的段都写一份草稿，外盘忙时可能超过 5 秒。
@testable import Agent
import Foundation
import Kernel
import Testing

private func ms(_ x: Int) -> Ticks { Ticks(x) * TimeBase.perSecond / 1000 }

/// 夹具读成 Agent 的文字稿：每 40 个词一句（句子不影响删）。
private func spoken() throws -> SourceTranscript {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/B-speech.json")
    let raw = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    let rows = try #require(raw["words"] as? [[Any]])
    let words = try rows.map { row in
        SourceTranscript.Word(text: try #require(row[0] as? String), start: ms(try #require(row[1] as? Int)),
                              end: ms(try #require(row[2] as? Int)), confidence: 0.9, trusted: row[3] as? Int == 1)
    }
    func spans(_ key: String) throws -> [Range<Ticks>] {
        try #require(raw[key] as? [[Int]]).map { ms($0[0])..<ms($0[1]) }
    }
    let sentences = stride(from: 0, to: words.count, by: 40).map {
        let r = $0..<min($0 + 40, words.count)
        return SourceTranscript.Sentence(text: words[r].map(\.text).joined(), words: r)
    }
    return SourceTranscript(words: words, sentences: sentences, uncovered: try spans("uncovered"), silences: try spans("silences"))
}

/// 一处口误：要删的词（序号范围）、它的真起止，前面留下的话的真终点、后面留下的话的真起点（毫秒）。
private struct Mistake {
    let words: ClosedRange<Int>
    let text: String
    let start, end, keptEnd, keptStart: Int
}

private let mistakes = [
    Mistake(words: 81...81, text: "嗯", start: 21_374, end: 21_599, keptEnd: 21_034, keptStart: 21_939),
    Mistake(words: 230...230, text: "那个", start: 60_679, end: 61_048, keptEnd: 60_339, keptStart: 61_388),
    Mistake(words: 382...382, text: "我们", start: 100_757, end: 101_145, keptEnd: 100_417, keptStart: 101_325),
    Mistake(words: 496...503, text: "活动定在周日下午", start: 130_197, end: 131_953, keptEnd: 129_857, keptStart: 132_293),
]

private let spokenAsset = ImportAsset(asset: Asset(id: "b", path: "/片/B.mov", bookmark: Data(), size: 1, modified: 0,
    fingerprint: "1111111111111111",
    media: MediaInfo(duration: ms(196_000), width: 1920, height: 1080, frameDuration: TimeBase.perSecond / 30,
                     variableFrameRate: false, codec: "avc1", bitDepth: 8, transfer: "BT.709", primaries: "BT.709",
                     matrix: "BT.709", rotation: 0, hasAudio: true)))
private let spokenClip = InsertClip(track: "a1", clip: Clip(id: "c", asset: "b", sourceIn: 0, sourceOut: ms(196_000), start: 0))

@Suite struct SpokenMistakeCutsTests {
    @Test func everyMistakeIsCutWholeWithoutTouchingTheKeptSpeech() throws {
        let t = try spoken()
        var doc = Document()
        _ = try spokenAsset.apply(to: &doc)
        _ = try spokenClip.apply(to: &doc)
        let refs = mistakes.flatMap { $0.words.map { WordCuts.Ref(clip: "c", word: $0) } }
        let cuts = try WordCuts.plan(refs, in: doc, transcripts: ["b": t], frame: TimeBase.perSecond / 30)
        #expect(cuts.map(\.text) == mistakes.map(\.text))
        for (cut, m) in zip(cuts, mistakes) {
            #expect(cut.start <= ms(m.start) && cut.end >= ms(m.end), "\(m.text) 没删干净：\(cut)")
            #expect(cut.start >= ms(m.keptEnd) && cut.end <= ms(m.keptStart), "\(m.text) 切到了留下的话：\(cut)")
        }
    }

    @Test func markedBoundariesGuideDeleteWordsOnTheSpokenFixture() async throws {
        let transcript = try spoken()
        let rig = try await Rig(start: false, asset: false)
        rig.media.transcripts = FakeTranscripts(["1111111111111111": .ready(transcript)])
        _ = try await rig.endpoint.perform(spokenAsset, actor: "user")
        _ = try await rig.endpoint.perform(spokenClip, actor: "user")
        let actor = "agent:落刀"
        let page = try #require(await rig.tools.call("read_transcript", arguments: ["limit": 1000], actor: actor)?.structured)
        let basis = try #require(page["basis"])
        let sentences = try #require(page["clips"]?.arrayValue?.first?["sentences"]?.arrayValue)
        let rows = sentences.flatMap { $0["words"]?.arrayValue ?? [] }
        try #require(rows.count == transcript.words.count)
        let refs = try rows.map { try #require($0.arrayValue?.first?.stringValue) }
        let marks = try rows.map { try #require($0.arrayValue?.last?.boolValue as Bool?) }
        #expect(refs == transcript.words.indices.map { "c#\($0)" })
        let boundaries = marks.indices.filter { marks[$0] }
        try #require(boundaries.first == 0 && boundaries.count == 71)
        let spans = zip(boundaries, boundaries.dropFirst() + [rows.count]).map { $0..<$1 }
        func delete(_ range: Range<Int>) async throws -> ToolResult {
            // 每段各开一份草稿，始终从同一份工程和 basis 开始。
            try #require(await rig.tools.call("delete_words", arguments: [
                "refs": .array(refs[range].map { .string($0) }), "basis": basis], actor: "\(actor) \(range.lowerBound)"))
        }
        var deleted: [Range<Int>] = []
        for range in spans {
            let result = try await delete(range)
            if result.isError {
                let message = result.content.first?["text"]?.stringValue ?? ""
                #expect(!message.contains("刀口附近没有停顿"), "\(range)：\(message)")
            } else {
                deleted.append(range)
            }
        }
        for mistake in mistakes {
            #expect(deleted.contains { $0.contains(mistake.words.lowerBound) && $0.contains(mistake.words.upperBound) }, "\(mistake.text)")
        }
        for k in [1, 151, 301, 451, 601] {
            try #require(!marks[k], "c#\(k)")
            let result = try await delete(k..<(k + 1))
            #expect(result.isError && result.content.first?["text"]?.stringValue?.contains("开头的刀口附近没有停顿") == true,
                    "\(k)：\(result.content)")
        }
    }
}
