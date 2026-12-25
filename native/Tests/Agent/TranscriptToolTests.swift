// 文字稿工具（read_transcript、transcribe），文字稿由假的 TranscriptProvider 给。核对：只给露出来的词、换成时间线
// 时间（片段裁过、同一素材用两次、两条轨交错）；分页每页不超过 limit，拼起来不重不漏；不可靠的词只给文字、没有 ref，
// 没有词时点的句子只给整句；没转好
// 的列在 missing；basis 跟着草稿变；transcribe 不点名时是在用的、有声音的素材；应用内助手把它们算「文字稿」。
// 一页的花费（`Page.looked`）跟页大小走，不跟文字稿和工程长短走。
@testable import Agent
import Foundation
import Kernel
import Testing

/// 按指纹给状态；记下问过哪些素材的状态、transcribe 收到的素材和等多久。
final class FakeTranscripts: TranscriptProvider, @unchecked Sendable {
    private let lock = NSLock()
    private let states: [String: TranscriptState]
    private var calls: [([String], Duration)] = []
    private var asked: [String] = []

    init(_ states: [String: TranscriptState]) { self.states = states }

    var requests: [([String], Duration)] { lock.withLock { calls } }
    var lookups: [String] { lock.withLock { asked } }

    func state(of asset: Asset) async -> TranscriptState {
        lock.withLock { asked.append(asset.id) }
        return states[asset.fingerprint] ?? .none
    }

    func transcription() -> @Sendable ([Asset], Duration) async -> [TranscriptState] {
        { [self] assets, wait in
            lock.withLock { calls.append((assets.map(\.id), wait)) }
            return assets.map { states[$0.fingerprint] ?? .queued }
        }
    }
}

private let half = second / 2
private let a1Print = "0000000000000000"

/// 40 个词，每半秒一个、长 0.3 秒（第 k 个在 [k/2, k/2 + 0.3) 秒），4 个一句；词 8…11 词时点不可靠；
/// 词 23 后面有一句没有词时点的「（笑）」，挂在词 23 的终点（11.8 秒）。
private let speech: SourceTranscript = {
    let words = (0..<40).map {
        SourceTranscript.Word(text: "字\($0)", start: Ticks($0) * half, end: Ticks($0) * half + second * 3 / 10,
                              confidence: $0 == 3 ? 0.456 : 0.9, trusted: !(8..<12).contains($0))
    }
    var sentences = (0..<10).map { s in
        SourceTranscript.Sentence(text: (4 * s..<4 * s + 4).map { "字\($0)" }.joined(), words: 4 * s..<4 * s + 4)
    }
    sentences.insert(SourceTranscript.Sentence(text: "（笑）", words: 24..<24), at: 6)
    return SourceTranscript(words: words, sentences: sentences)
}()

private func register(_ rig: Rig, _ id: String, print: String, audio: Bool) async throws {
    let media = MediaInfo(duration: 60 * second, width: 1920, height: 1080, frameDuration: second / 25, variableFrameRate: false,
                          codec: "avc1", bitDepth: 8, transfer: "BT.709", primaries: "BT.709", matrix: "BT.709", rotation: 0,
                          hasAudio: audio)
    _ = try await rig.endpoint.perform(ImportAsset(asset: Asset(id: id, path: "/片/\(id).mov", bookmark: Data(), size: 1,
                                                                modified: 0, fingerprint: print, media: media)), actor: "user")
}

private func place(_ rig: Rig, _ id: String, asset: String = "a1", track: String = "v1", in i: Ticks, out o: Ticks,
                   at start: Ticks) async throws {
    let args: JSONValue = ["track": .string(track), "clip": ["id": .string(id), "asset": .string(asset), "in": .int(i),
                                                             "out": .int(o), "start": .int(start)]]
    _ = try await rig.endpoint.perform(name: "insert_clip", params: args.data, actor: "user")
}

/// c1：素材 1…5 秒放在 0 秒；c2：同一素材 10…12 秒放在 5 秒；c3：另一轨，素材 3…4 秒放在 2.1 秒；
/// c4：a2（在转）放在 7 秒；c5：a3（没有声音）放在 8 秒；a4 登记了没放上去。
private func timeline(_ provider: FakeTranscripts? = nil) async throws -> Rig {
    let rig = try await Rig(start: false)
    rig.media.transcripts = provider ?? FakeTranscripts([a1Print: .ready(speech), "2222222222222222": .running(progress: 0.25)])
    try await register(rig, "a2", print: "2222222222222222", audio: true)
    try await register(rig, "a3", print: "3333333333333333", audio: false)
    try await register(rig, "a4", print: "4444444444444444", audio: true)
    try await place(rig, "c1", in: second, out: 5 * second, at: 0)
    try await place(rig, "c2", in: 10 * second, out: 12 * second, at: 5 * second)
    try await place(rig, "c3", track: "v2", in: 3 * second, out: 4 * second, at: 2 * second + second / 10)
    try await place(rig, "c4", asset: "a2", in: 0, out: second, at: 7 * second)
    try await place(rig, "c5", asset: "a3", in: 0, out: second, at: 8 * second)
    return rig
}

private let agent = "agent:测试 1.0"

private func read(_ rig: Rig, _ args: [String: JSONValue] = [:], tools: AgentTools? = nil) async throws -> JSONValue {
    let r = try #require(await (tools ?? rig.tools).call("read_transcript", arguments: args, actor: agent))
    #expect(!r.isError, "\(r.content)")
    return try #require(r.structured)
}

/// 一页里列出来的项：词是 ref，不可靠的词（ref 是 null）和没有词时点的句子是「片段:文字」。
private func refs(_ page: JSONValue) -> [String] {
    (page["clips"]?.arrayValue ?? []).flatMap { clip in
        (clip["sentences"]?.arrayValue ?? []).flatMap { s -> [String] in
            let shown = { (text: JSONValue?) in "\(clip["clip"]?.stringValue ?? ""):\(text?.stringValue ?? "")" }
            if let words = s["words"]?.arrayValue {
                return words.compactMap { w in w.arrayValue.map { $0[0].stringValue ?? shown($0[1]) } }
            }
            return [shown(s["text"])]
        }
    }
}

private func word(_ page: JSONValue, _ ref: String) -> [JSONValue]? {
    for clip in page["clips"]?.arrayValue ?? [] {
        for s in clip["sentences"]?.arrayValue ?? [] {
            if let w = s["words"]?.arrayValue?.first(where: { $0.arrayValue?.first?.stringValue == ref }) { return w.arrayValue }
        }
    }
    return nil
}

@Suite struct TranscriptToolTests {
    /// 露出来的（中点落在片段 [in, out) 里的）词按时间线位置排：c1 的词 2…9（8、9 不可靠，没有 ref），c3 的词 6、7 插在
    /// 中间，c2 的词 20…23。每页不超过 limit，各页拼起来不重不漏；next 接得上。
    @Test func pagesCoverEveryVisibleWordOnceInTimelineOrder() async throws {
        let provider = FakeTranscripts([a1Print: .ready(speech), "2222222222222222": .running(progress: 0.25)])
        let rig = try await timeline(provider)
        let all = try await read(rig)
        #expect(provider.lookups.sorted() == ["a1", "a2"])  // 一页里每个素材只问一次（a1 有三个片段）
        let expected = ["c1#2", "c1#3", "c1#4", "c1#5", "c1#6", "c1#7", "c1:字8", "c1:字9", "c3#6", "c3#7",
                        "c2#20", "c2#21", "c2#22", "c2#23", "c2:（笑）"]
        #expect(refs(all) == expected && all["items"] == 15 && all["more"] == false && all["next"] == nil)
        var pages: [[String]] = [], from: Int64 = 0
        while pages.count < 20 {
            let page = try await read(rig, ["from": .int(from), "limit": 4])
            pages.append(refs(page))
            guard page["more"] == true, let next = page["next"]?.intValue else { break }
            #expect(next > from)
            from = next
        }
        #expect(pages.map(\.count) == [4, 4, 4, 3])
        #expect(pages[1].sorted() == ["c1#6", "c1#7", "c3#6", "c3#7"])  // 两条轨按时间交错：2.15、2.25、2.65、2.75 秒
        #expect(pages.flatMap { $0 }.sorted() == expected.sorted())
    }

    /// 时间换成时间线时间、夹在片段里；置信度带上；不可靠的词照样给文字和时间，ref 是 null；没有词时点的句子只给
    /// 整句和大概的起止；只看一段、一轨。
    @Test func timesAreOnTheTimelineAndUntrustedWordsHaveNoRef() async throws {
        let rig = try await timeline()
        let all = try await read(rig)
        #expect(word(all, "c1#2") == ["c1#2", "字2", 0, .int(second * 3 / 10), 0.9, true])
        #expect(word(all, "c1#3")?[4] == 0.46)
        #expect(word(all, "c2#20") == ["c2#20", "字20", .int(5 * second), .int(5 * second + second * 3 / 10), 0.9, true])
        #expect(word(all, "c3#6") == ["c3#6", "字6", .int(2 * second + second / 10), .int(2 * second + second * 4 / 10), 0.9, true])
        let c1 = try #require(all["clips"]?.arrayValue?.first { $0["clip"] == "c1" })
        #expect(c1["track"] == "v1" && c1["asset"] == "a1" && c1["start"] == 0 && c1["end"] == .int(4 * second))
        let untrusted = try #require(c1["sentences"]?.arrayValue?.last)
        #expect(untrusted == ["text": "字8字9字10字11",
                              "words": [[.null, "字8", .int(3 * second), .int(3 * second + second * 3 / 10), 0.9, .null],
                                        [.null, "字9", .int(3 * second + half), .int(4 * second - second / 5), 0.9, .null]]])
        #expect(c1["sentences"]?.arrayValue?.first?["text"] == "字0字1字2字3")  // 整句文字，哪怕只露出一半
        #expect(c1["sentences"]?.arrayValue?.map { $0["words"]?.arrayValue?.count ?? 0 } == [2, 4, 2])  // 词 2、3 | 4…7 | 8、9
        let c2 = try #require(all["clips"]?.arrayValue?.first { $0["clip"] == "c2" })
        #expect(c2["sentences"]?.arrayValue?.last == ["text": "（笑）", "start": .int(6 * second + second * 8 / 10),
                                                      "end": .int(6 * second + second * 8 / 10)])

        let window = try await read(rig, ["from": .int(2 * second), "to": .int(3 * second)])
        #expect(refs(window).sorted() == ["c1#6", "c1#7", "c3#6", "c3#7"] && window["more"] == false)
        #expect(word(window, "c1#6")?[5] == false && word(window, "c3#6")?[5] == true)
        #expect(refs(try await read(rig, ["track": "v2"])) == ["c3#6", "c3#7"])
        let bad = await rig.tools.call("read_transcript", arguments: ["track": "v9"], actor: agent)
        #expect(bad?.isError == true)
    }

    /// 没转好的素材列在 missing 里带状态；没有声音的不列。没接上转写时说清楚。
    @Test func missingTranscriptsAreListedWithTheirState() async throws {
        let rig = try await timeline()
        let all = try await read(rig)
        #expect(all["missing"] == [["asset": "a2", "status": "running", "progress": 0.25]])
        let bare = try await Rig(start: false)
        let r = await bare.tools.call("read_transcript", arguments: [:], actor: agent)
        #expect(r?.isError == true && r?.content.first?["text"]?.stringValue?.contains("还没接上") == true)
    }

    /// basis：没有草稿时是作品和工程的序号；有草稿时带同一个作品，随步骤变，撤一步再做另一步（步数一样）也不一样。
    @Test func basisNamesTheDocumentThatWasRead() async throws {
        let rig = try await timeline()
        let seq = await rig.endpoint.lastSeq
        let project = await rig.endpoint.projectBasis
        #expect(project.hasPrefix("project:") && project.hasSuffix(":\(seq)"))
        #expect(try await read(rig)["basis"] == .string(project))
        let work = project.split(separator: ":")[1]
        _ = await rig.tools.call("insert_clip", arguments: insertArgs("d1", track: "v3"), actor: agent)
        let one = try #require(try await read(rig)["basis"]?.stringValue)
        #expect(one.hasPrefix("draft:\(work):") && one.contains(":\(seq):1:"))
        _ = await rig.tools.call("undo", arguments: [:], actor: agent)
        _ = await rig.tools.call("insert_clip", arguments: insertArgs("d2", track: "v3"), actor: agent)
        let other = try #require(try await read(rig)["basis"]?.stringValue)
        #expect(other.contains(":\(seq):1:") && other != one)
        #expect(try await read(rig)["basis"]?.stringValue == other)
        #expect(try await read(rig, ["source": "project"])["basis"] == .string(project))
    }

    /// 不点名时是时间线上在用的、有声音的素材（没放上去的 a4 不算），没有声音的回 no_audio；wait 原样交给应用。
    @Test func transcribeDefaultsToTheAudibleAssetsInUse() async throws {
        let provider = FakeTranscripts([a1Print: .ready(speech), "2222222222222222": .failed("没装转写环境")])
        let rig = try await timeline(provider)
        let r = try #require(await rig.tools.call("transcribe", arguments: ["wait": 5], actor: agent))
        #expect(!r.isError)
        #expect(r.structured?["assets"] == [["asset": "a1", "status": "done", "sentences": 11, "words": 40],
                                            ["asset": "a2", "status": "failed", "error": "没装转写环境"],
                                            ["asset": "a3", "status": "no_audio"]])
        let named = try #require(await rig.tools.call("transcribe", arguments: ["assets": ["a4", "a4"]], actor: agent))
        #expect(named.structured?["assets"] == [["asset": "a4", "status": "queued"]])
        #expect(provider.requests.map(\.0) == [["a1", "a2"], ["a4"]])
        #expect(provider.requests.map(\.1) == [.seconds(5), .zero])
        let unknown = await rig.tools.call("transcribe", arguments: ["assets": ["a9"]], actor: agent)
        #expect(unknown?.isError == true && unknown?.content.first?["text"]?.stringValue?.contains("没有素材 a9") == true)
        let tooLong = await rig.tools.call("transcribe", arguments: ["wait": 121], actor: agent)
        #expect(tooLong?.isError == true)
    }

    /// 在转的带阶段，没有就不写；失败的带原因。
    @Test func runningCarriesItsStage() async throws {
        let rig = try await timeline(FakeTranscripts([a1Print: .running(progress: 0.25, stage: "checking"),
                                                      "2222222222222222": .failed("坏了")]))
        let r = try #require(await rig.tools.call("transcribe", arguments: [:], actor: agent))
        #expect(r.structured?["assets"]?.arrayValue?.prefix(2) == [
            ["asset": "a1", "status": "running", "progress": 0.25, "stage": "checking"],
            ["asset": "a2", "status": "failed", "error": "坏了"]])
        #expect(try await read(rig)["missing"]?.arrayValue?.last?["error"] == "坏了")
        #expect(TranscriptTools.statusJSON("a", .running(progress: 0.25)) == ["asset": "a", "status": "running", "progress": 0.25])
    }

    /// 两条轨同一位置的词（limit 1）：一起给完再往后，不卡在原地、不重复。
    @Test func wordsAtTheSamePlaceOnTwoTracksDoNotStallPaging() async throws {
        let rig = try await Rig(start: false)
        rig.media.transcripts = FakeTranscripts([a1Print: .ready(speech)])
        try await place(rig, "c1", in: second, out: 2 * second, at: 0)
        try await place(rig, "c9", track: "v2", in: second, out: 2 * second, at: 0)
        var pages: [[String]] = [], from: Int64 = 0
        while pages.count < 10 {
            let page = try await read(rig, ["from": .int(from), "limit": 1])
            pages.append(refs(page).sorted())
            guard page["more"] == true, let next = page["next"]?.intValue else { break }
            from = next
        }
        #expect(pages == [["c1#2", "c9#2"], ["c1#3", "c9#3"]])
    }

    /// 文字稿里词的先后和时间对不上（后一个词更早）、同一轨上几个词在同一位置：照时间线位置排，同一位置的一起给，
    /// 分页不卡住。
    @Test func itemsFollowTheTimelineEvenWhenTheTranscriptIsOutOfOrder() async throws {
        let at: [(String, Double)] = [("乙", 2), ("甲", 1), ("丙", 3), ("丁", 3), ("戊", 3)]
        let words = at.map { SourceTranscript.Word(text: $0.0, start: Ticks($0.1 * 10) * second / 10,
                                                   end: Ticks($0.1 * 10 + 2) * second / 10, confidence: 0.9, trusted: true) }
        let odd = SourceTranscript(words: words, sentences: [.init(text: "乙甲丙丁戊", words: 0..<5)])
        let rig = try await Rig(start: false)
        rig.media.transcripts = FakeTranscripts([a1Print: .ready(odd)])
        try await place(rig, "c1", in: 0, out: 4 * second, at: 0)
        #expect(refs(try await read(rig)) == ["c1#1", "c1#0", "c1#2", "c1#3", "c1#4"])
        var pages: [[String]] = [], from: Int64 = 0
        while pages.count < 10 {
            let page = try await read(rig, ["from": .int(from), "limit": 1])
            pages.append(refs(page))
            guard page["more"] == true, let next = page["next"]?.intValue else { break }
            from = next
        }
        #expect(pages == [["c1#1"], ["c1#0"], ["c1#2", "c1#3", "c1#4"]])
    }

    /// 一轨上一长串没有声音的片段：一页最多看 200 个就停，next 指到没看的那个，下一页接着读，不漏后面的词。
    @Test func aLongRunOfSilentClipsIsReadAcrossPages() async throws {
        let rig = try await Rig(start: false)
        rig.media.transcripts = FakeTranscripts([a1Print: .ready(speech)])
        try await register(rig, "a3", print: "3333333333333333", audio: false)
        try await place(rig, "c1", in: second, out: 2 * second, at: 21 * second)
        var doc = await rig.endpoint.document()
        for i in 0..<201 {
            _ = try InsertClip(track: "v1", clip: Clip(id: "s\(i)", asset: "a3", sourceIn: 0,
                sourceOut: second / 10, start: Ticks(i) * second / 10)).apply(to: &doc)
        }
        let probe = ProbeEndpoint(engine: rig.endpoint)
        probe.show(doc)
        let tools = AgentTools(endpoint: probe, media: rig.media)
        let first = try await read(rig, tools: tools)
        #expect(refs(first).isEmpty && first["more"] == true && first["next"] == .int(20 * second))
        let rest = try await read(rig, ["from": .int(20 * second)], tools: tools)
        #expect(refs(rest) == ["c1#2", "c1#3"] && rest["more"] == false)
        // 从 20 秒读：二分找到起点，不从头一个个看那 200 个片段。
        var page = TranscriptTools.Page(doc: doc, from: 20 * second, to: .max, limit: 300, read: rig.media.transcripts!.reader())
        await page.scan(doc.tracks[0], index: 0)
        #expect(page.hits.count == 2 && page.looked <= 30)
    }

    /// 一页的花费跟页大小走，不跟文字稿长短走（第 1 条）：10 万个词（约 55 分钟）的文字稿，读中间 1 秒（limit 1000）
    /// 只看那 30 个词加几次二分；读开头一页和末尾一页看的一样多。
    @Test func aPageLooksAtThePageNotTheWholeTranscript() async throws {
        let step = second / 30
        let words = (0..<100_000).map {
            SourceTranscript.Word(text: "字", start: Ticks($0) * step, end: Ticks($0) * step + step / 2, confidence: 0.9,
                                  trusted: true)
        }
        let sentences = (0..<10_000).map { SourceTranscript.Sentence(text: "十个字", words: 10 * $0..<10 * $0 + 10) }
        let provider = FakeTranscripts([a1Print: .ready(SourceTranscript(words: words, sentences: sentences))])
        let rig = try await Rig(start: false)
        rig.media.transcripts = provider
        try await place(rig, "c1", in: 0, out: 3400 * second, at: 0)
        let doc = await rig.endpoint.currentState().document
        func look(from: Ticks, to: Ticks = .max, limit: Int) async -> (looked: Int, hits: Int) {
            var page = TranscriptTools.Page(doc: doc, from: from, to: to, limit: limit, read: provider.reader())
            await page.scan(doc.tracks[0], index: 0)
            return (page.looked, page.hits.count)
        }
        let middle = await look(from: 1000 * second, to: 1001 * second, limit: 1000)
        #expect(middle.hits == 30 && middle.looked <= 30 + 40)  // 两次二分各 17 步上下，一个片段
        let first = await look(from: 0, limit: 300), last = await look(from: 3320 * second, limit: 300)
        #expect(first.hits == 301 && last.hits == 301 && abs(first.looked - last.looked) <= 2 && first.looked <= 301 + 40)

        var page = TranscriptTools.Page(doc: doc, from: 1000 * second, to: .max, limit: 300, read: provider.reader())
        await page.scan(doc.tracks[0], index: 0)
        let (hits, _) = page.finish()
        let before = page.looked
        let clips = TranscriptTools.group(hits, frame: TranscriptTools.frame(doc), looked: &page.looked)
        #expect(refs(["clips": .array(clips)]).count == 300)
        #expect(page.looked - before == hits.count)
    }

    /// 应用内助手：两个工具的结果算「文字稿」，没同意就整个不发，模型只知道没发。
    @Test func assistantAsksForTheTranscriptScope() async throws {
        let rig = try await timeline()
        let model = ScriptedModel([
            ModelResponse(content: [ContentBlock.toolUse(id: "u1", name: "read_transcript", input: [:]),
                                    ContentBlock.toolUse(id: "u2", name: "read_project", input: [:])], stopReason: "tool_use"),
            ModelResponse(content: [ContentBlock.text("好")], stopReason: "end_turn")])
        let gate = Gate(allow: [.projectStructure])
        let reply = try await Assistant(model: model, tools: rig.tools, consent: gate).send("看看说了什么")
        #expect(await gate.asked == [[.projectStructure, .mediaPaths, .transcripts]])  // read_project 带素材路径
        #expect(reply.toolCalls.map(\.withheld) == [[.transcripts], [.mediaPaths]])
        let sent = try #require(await model.requests.last?.messages.last?.content)
        #expect(inner(sent[0]).contains("文字稿") && inner(sent[0]).contains("用户没同意") && !inner(sent[0]).contains("字2"))
        #expect(inner(sent[1]).contains("c1"))
    }
}
