// 口播去口误一条走到导出（S11，STATE 第 26 条）。素材是外盘临时目录里现写的 WAV：六个「词」是六个频率不同的短音；
// 文字稿夹具按 Workers 的格式（版本 3）写进作品目录的 transcripts/<指纹>.json，经真的 TranscriptionService 读（不起
// 转写进程）。Agent 读文字稿、按词删、提交，用户采用，真导出成片再解出 PCM：删掉的音没了，留下的按顺序前移；旧的
// basis 再删被拒；撤销一步全部回来。时间线上没有画面，帧格按 30 帧。删词等文字稿时用户在应用里换了作品（WorkEndpoint
// 只换目标），两个作品日志步数一样：basis 带作品，内核核对不上，哪个作品都不删。
import AVFoundation
@testable import Agent
import Foundation
import Kernel
import Media
import Testing

private let second = TimeBase.perSecond
private let rate = 48000.0

/// 第 k 个词「一…六」是 (400 + 200k) Hz、幅度 0.25 的正弦，在 [0.2 + 0.5k, 0.5 + 0.5k) 秒；其余静音，共 3.2 秒。
private struct Tone {
    let text: String
    let hz, from, to: Double
}

private let tones = ["一", "二", "三", "四", "五", "六"].enumerated().map {
    Tone(text: $0.element, hz: 400 + 200 * Double($0.offset), from: 0.2 + 0.5 * Double($0.offset), to: 0.5 + 0.5 * Double($0.offset))
}

private func ticks(_ seconds: Double) -> Ticks { Ticks((seconds * Double(second)).rounded()) }

private func writeSpeech(_ url: URL) throws {
    let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
                                   AVLinearPCMBitDepthKey: 16]
    let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
    let frames = AVAudioFrameCount(3.2 * rate)
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames))
    buffer.frameLength = frames
    let samples = try #require(buffer.floatChannelData)[0]
    for n in 0..<Int(frames) { samples[n] = 0 }
    for t in tones {
        for n in Int(t.from * rate)..<Int(t.to * rate) { samples[n] = Float(0.25 * sin(2 * .pi * t.hz * Double(n) / rate)) }
    }
    try file.write(from: buffer)
    file.close()
}

/// 转写结果的夹具，写到 Transcriber 读缓存的位置：一句，词时点都可靠，没有没被词盖住的说话；静音是音和音之间。
private func writeTranscript(_ identity: FileIdentity, in work: URL) throws {
    let words = tones.map {
        "{\"text\": \"\($0.text)\", \"start\": \(ticks($0.from)), \"end\": \(ticks($0.to)), \"confidence\": 0.9, \"trusted\": true}"
    }
    let quiet = zip([0] + tones.map(\.to), tones.map(\.from) + [3.2]).map {
        "{\"start\": \(ticks($0.0)), \"end\": \(ticks($0.1))}"
    }
    let json = """
        {"version": 3, "fingerprint": "\(identity.fingerprint)", "sourceModified": \(identity.modified), "timingTrusted": true,
         "segments": [{"words": [\(words.joined(separator: ", "))]}], "uncovered": [],
         "silences": [\(quiet.joined(separator: ", "))]}
        """
    let dir = work.appendingPathComponent("transcripts")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try Data(json.utf8).write(to: dir.appendingPathComponent(identity.fingerprint + ".json"))
}

/// 成片的声音解成 48k 单声道浮点。
private func decode(_ url: URL) async throws -> [Float] {
    let asset = AVURLAsset(url: url)
    let reader = try AVAssetReader(asset: asset)
    let settings: [String: any Sendable] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
                                            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
                                            AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false]
    let output = AVAssetReaderAudioMixOutput(audioTracks: try await asset.loadTracks(withMediaType: .audio), audioSettings: settings)
    let provider = reader.outputProvider(for: output)
    try reader.start()
    var pcm: [Float] = []
    while let buffer = try await provider.next() {
        buffer.withUnsafeSampleBuffer { sb in
            guard let block = CMSampleBufferGetDataBuffer(sb) else { return }
            let n = CMBlockBufferGetDataLength(block) / 4
            var chunk = [Float](repeating: 0, count: n)
            chunk.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: n * 4, destination: $0.baseAddress!) }
            pcm += chunk
        }
    }
    return pcm
}

/// [from, to) 秒里 `hz` 的幅度（Goertzel）：整段是幅度 A 的这个频率时约为 A。
private func level(_ pcm: [Float], _ hz: Double, from: Double, to: Double) -> Double {
    let x = pcm[min(pcm.count, Int(from * rate))..<min(pcm.count, Int(to * rate))]
    let c = 2 * cos(2 * .pi * hz / rate)
    var s1 = 0.0, s2 = 0.0
    for v in x { (s1, s2) = (Double(v) + c * s1 - s2, s1) }
    return 2 * sqrt(max(0, s1 * s1 + s2 * s2 - c * s1 * s2)) / Double(max(x.count, 1))
}

/// 读到文字稿以后跑一次 `then`（只跑一次；用来在删词等文字稿的那一刻换作品）。
private final class SwitchOnRead: TranscriptProvider, @unchecked Sendable {
    private let inner: TranscriptionService
    private let lock = NSLock()
    private var then: (@Sendable () -> Void)?

    init(_ inner: TranscriptionService) { self.inner = inner }
    func arm(_ f: @escaping @Sendable () -> Void) { lock.withLock { then = f } }
    func state(of asset: Asset) async -> TranscriptState {
        let s = await inner.state(of: asset)
        lock.withLock { defer { then = nil }; return then }?()
        return s
    }
    func transcription() -> @Sendable ([Asset], Duration) async -> [TranscriptState] { inner.transcription() }
}

/// 作品目录 `work` 里新建工程：登记口播素材、放到 a1 上（两条日志），文字稿夹具写好。
private func openWork(_ work: URL, media: URL) async throws -> Engine {
    let identity = try FileIdentity.read(media.path)
    try writeTranscript(identity, in: work)
    let engine = try Engine.open(work.appendingPathComponent("工程.db").path)
    let info = MediaInfo(try await MediaProbe.probe(media))
    #expect(info.duration == ticks(3.2))
    _ = try await engine.perform(ImportAsset(id: "a", identity: identity, media: info), actor: "user")
    _ = try await engine.perform(InsertClip(track: "a1", clip: Clip(id: "c", asset: "a", sourceIn: 0, sourceOut: info.duration,
                                                                     start: 0)), actor: "user")
    return engine
}

@Suite struct WordCutsEndToEndTests {
    private let gate = FileGate(label: "素材", callbackQueue: DispatchQueue(label: "测试回调"))
    private let agent = "agent:测试 1.0"

    private func call(_ tools: AgentTools, _ name: String, _ args: [String: JSONValue] = [:]) async throws -> ToolResult {
        try #require(await tools.call(name, arguments: args, actor: agent))
    }

    @MainActor @Test func oneAssistantRequestWaitsForTheReviewBarBeforeExporting() async throws {
        let dir = try scratchDir()
        let media = dir.appendingPathComponent("口播.wav"), work = dir.appendingPathComponent("作品")
        let out = dir.appendingPathComponent("助手成片.mov")
        try writeSpeech(media)
        let engine = try await openWork(work, media: media)
        let transcriber = TranscriptionService(gate: gate, library: dir.path)
        transcriber.attach(work)
        let (reads, signal) = AsyncStream<DraftView>.makeStream()
        let deadline = ReviewTestDeadline()
        let review = DraftReview(engine, sleep: deadline.sleep) { id in
            let view = try await engine.draft(id)
            if let view { signal.yield(view) }
            return view
        }
        let suite = "word-cuts-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ScriptedModel([reply("流程中断")]) {
            SpokenCutModel.next($0, path: out.path)
        }
        let service = AssistantService(preferences: AssistantPreferences(defaults), keys: MemoryKeyStore(), ask: { scopes in
            Dictionary(uniqueKeysWithValues: scopes.map { ($0, .session) })
        }, model: model)
        service.attach(.init(id: "口播", name: "口播", engine: engine),
                       media: MediaHooks(exporter: SpeechExporter(engine: engine), transcripts: transcriber), review: review)
        let session = try #require(service.session)
        let queue = EditQueue(engine: engine)
        let editing = Task {
            defer { signal.finish() }
            return try await session.send("把这条口播里的三四和六剪掉，等我采用后导出")
        }
        defer { editing.cancel() }
        var started = reads.makeAsyncIterator()
        let draft = try #require(await started.next())
        try #require(draft.status == .pending)
        #expect(await engine.lastSeq == 2)
        #expect(!FileManager.default.fileExists(atPath: out.path))
        let decision = await withCheckedContinuation { reply in
            queue.enqueueReview(draft.id, adopt: true) { reply.resume(returning: $0) }
        }
        try #require(decision == .done)
        let adopted = try await engine.draft(draft.id)
        try #require(adopted?.status == .adopted && adopted?.adoptedSeq == 3 && adopted?.closedBy == "user")
        let result = try await editing.value
        try #require(result.toolCalls.map(\.name) == ["transcribe", "read_transcript", "delete_words", "propose", "await_review", "export_video"])
        try #require(result.toolCalls.allSatisfy { !$0.isError && $0.withheld.isEmpty })
        #expect(result.text == "口播已导出")
        try #require(FileManager.default.fileExists(atPath: out.path))
        let pcm = try await decode(out)
        #expect(!pcm.isEmpty && level(pcm, tones[4].hz, from: 1.25, to: 1.45) > 0.2)
        #expect(level(pcm, tones[2].hz, from: 1.25, to: 1.45) < 0.01)
        service.attach(nil)
        await queue.closeEngine()
    }

    @MainActor @Test func builtinFlubSkeletonProposesWithItsMethodVersion() async throws {
        let rig = try Rig()
        defer { rig.clean() }
        let library = MethodHash.library(directory: rig.dir.path, builtins: BuiltinMethods.spoken)
        let method = try #require(library.all().first { $0.definition.name == "去口误和重复" })
        let media = rig.dir.appendingPathComponent("口播.wav"), work = rig.dir.appendingPathComponent("作品")
        try writeSpeech(media)
        let engine = try await openWork(work, media: media)
        let transcriber = TranscriptionService(gate: gate, library: rig.dir.path)
        transcriber.attach(work)
        let model = ScriptedModel([reply("口播删词建议已提交")]) { SpokenCutModel.next($0) }
        let service = rig.service(model: model, ask: { scopes in
            Dictionary(uniqueKeysWithValues: scopes.map { ($0, .session) })
        })
        service.attach(.init(id: "口播", name: "口播", engine: engine), media: MediaHooks(transcripts: transcriber))
        let session = try #require(service.session)
        try await session.startMethod(method.definition.id, in: library)
        let answer = try await session.send("把这条口播里说错的三四和六剪掉")
        let request = try #require(await model.requests.first)
        #expect(request.system.contains(method.definition.skillMarkdown))
        #expect(Set(request.tools.map(\.name)) == ["read_transcript", "delete_words", "propose", "await_review"])
        #expect(answer.toolCalls.map(\.name) == ["read_transcript", "delete_words", "propose"])
        #expect(answer.toolCalls.allSatisfy { !$0.isError && $0.withheld.isEmpty })
        let draft = try #require(await engine.liveDrafts().first)
        #expect(draft.status == .pending && draft.actor == "agent:assistant")
        #expect(draft.title.hasSuffix("〔方法 \(method.definition.id)@1〕"))
        #expect(await engine.lastSeq == 2)
        service.attach(nil)
        await engine.close()
    }

    @Test func aFlubIsCutFromTheExportAndOneUndoBringsItBack() async throws {
        let dir = try scratchDir()
        let media = dir.appendingPathComponent("口播.wav"), work = dir.appendingPathComponent("作品")
        try writeSpeech(media)
        let engine = try await openWork(work, media: media)
        let before = await engine.document()

        // 转写环境没装（作品库目录里没有 transcription.json）：只读已有的文字稿。
        let service = TranscriptionService(gate: gate, library: dir.path)
        service.attach(work)
        let tools = AgentTools(endpoint: engine, media: MediaHooks(transcripts: service))
        let page = try await call(tools, "read_transcript")
        let words = (page.structured?["clips"]?.arrayValue ?? []).flatMap { clip in
            (clip["sentences"]?.arrayValue ?? []).flatMap { $0["words"]?.arrayValue ?? [] }
        }.compactMap(\.arrayValue)
        #expect(words.map { $0[1].stringValue ?? "" } == tones.map(\.text), "\(String(describing: page.content))")
        let basis = try #require(page.structured?["basis"]?.stringValue)

        // 删「三」「四」（说错重说）和「六」：两刀，停顿中点 1.1、2.1 秒；2.6 秒到片段结尾。
        let refs: [JSONValue] = [2, 3, 5].compactMap { words[$0].first }
        let cut = try await call(tools, "delete_words", ["refs": .array(refs), "basis": .string(basis)])
        #expect(!cut.isError, "\(String(describing: cut.content))")
        #expect(cut.structured?["cuts"] == [["start": .int(ticks(1.1)), "end": .int(ticks(2.1)), "text": "三四"],
                                            ["start": .int(ticks(2.6)), "end": .int(ticks(3.2)), "text": "六"]])
        let again = try await call(tools, "delete_words", ["refs": .array(refs), "basis": .string(basis)])
        #expect(again.isError && again.content.first?["text"]?.stringValue?.contains("basis 对不上") == true)

        let title = try #require(cut.structured?["title"]?.stringValue)
        #expect(title == "删词 2 处：三四、六")
        let proposed = try await call(tools, "propose", ["title": .string(title)])
        let id = try #require(proposed.structured?["draft"]?.intValue)
        #expect(await engine.document().tracks == before.tracks, "采用前工程不变")
        _ = try await engine.adoptDraft(id, actor: "user")
        #expect(try await engine.draft(id)?.title == title)

        let out = dir.appendingPathComponent("成片.mov")
        let summary = try await Exporter().export(await engine.document(), to: out)
        #expect(summary.duration == ticks(1.6))
        let pcm = try await decode(out)
        // 留下的「一」「二」「五」在成片的 0.2、0.7、1.2 秒起，各 0.3 秒；量中间 0.2 秒。删掉的三个频率整条都几乎没有。
        for (k, at) in [(0, 0.2), (1, 0.7), (4, 1.2)] {
            let levels = tones.map { level(pcm, $0.hz, from: at + 0.05, to: at + 0.25) }
            #expect(levels[k] > 0.2 && levels.indices.allSatisfy { $0 == k || levels[$0] < 0.01 }, "「\(tones[k].text)」：\(levels)")
        }
        for k in [2, 3, 5] {
            let worst = stride(from: 0.0, to: 1.5, by: 0.1).map { level(pcm, tones[k].hz, from: $0, to: $0 + 0.2) }.max() ?? 1
            #expect(worst < 0.01, "「\(tones[k].text)」还在：\(worst)")
        }

        // 采用是一条日志：撤销一步全部回来。
        _ = try await engine.undo(actor: "user")
        #expect(await engine.document().tracks == before.tracks)
        await engine.close()
    }

    @Test func switchingWorksWhileCuttingCutsNothing() async throws {
        let dir = try scratchDir()
        let media = dir.appendingPathComponent("口播.wav")
        try writeSpeech(media)
        let a = try await openWork(dir.appendingPathComponent("甲"), media: media)
        let b = try await openWork(dir.appendingPathComponent("乙"), media: media)
        let endpoint = WorkEndpoint()
        endpoint.attach(.init(id: "甲", name: "甲", engine: a))
        let service = TranscriptionService(gate: gate, library: dir.path)
        service.attach(dir.appendingPathComponent("甲"))
        let provider = SwitchOnRead(service)
        let tools = AgentTools(endpoint: endpoint, media: MediaHooks(transcripts: provider))
        let page = try await call(tools, "read_transcript")
        let basis = try #require(page.structured?["basis"]?.stringValue)
        let ref = try #require(page.structured?["clips"]?.arrayValue?.first?["sentences"]?.arrayValue?.first?["words"]?
            .arrayValue?[2].arrayValue?.first)

        provider.arm { endpoint.attach(.init(id: "乙", name: "乙", engine: b)) }
        let cut = try await call(tools, "delete_words", ["refs": [ref], "basis": .string(basis)])
        #expect(cut.isError && cut.content.first?["text"]?.stringValue?.contains("刚变了") == true,
                "\(String(describing: cut.content))")
        for engine in [a, b] {
            #expect(await engine.openDraft(of: agent) == nil)
            await engine.close()
        }
    }
}

private struct SpeechExporter: ExportProvider {
    let engine: Engine

    func export(_ request: ExportRequest, actor: String) async throws -> ExportResult {
        let path = try #require(request.path)
        let result = try await Exporter().export(await engine.exportDocument(), to: URL(fileURLWithPath: path))
        return ExportResult(path: path, duration: Double(result.duration) / Double(second), bytes: result.bytes)
    }
}

private enum SpokenCutModel {
    static func next(_ request: ModelRequest, path: String? = nil) -> ModelResponse? {
        func call(_ name: String, _ input: JSONValue = [:]) -> ModelResponse {
            ModelResponse(content: [ContentBlock.toolUse(id: name, name: name, input: input)], stopReason: "tool_use")
        }
        guard let block = request.messages.last?.content.last, let previous = block["tool_use_id"]?.stringValue else {
            return path == nil ? call("read_transcript") : call("transcribe", ["wait": 120])
        }
        guard block["is_error"] == false, let text = block["content"]?.arrayValue?.first?["text"]?.stringValue,
              let result = try? JSONValue.parse(Data(text.utf8)) else { return nil }
        switch previous {
        case "transcribe" where result["assets"]?.arrayValue?.first?["status"] == "done":
            return call("read_transcript")
        case "read_transcript":
            let words = (result["clips"]?.arrayValue?.first?["sentences"]?.arrayValue ?? [])
                .flatMap { $0["words"]?.arrayValue ?? [] }.compactMap(\.arrayValue)
            guard words.count == 6, [2, 4, 5].allSatisfy({ words[$0].last == true }), let basis = result["basis"] else { return nil }
            return call("delete_words", ["refs": .array([2, 3, 5].map { words[$0][0] }), "basis": basis])
        case "delete_words":
            guard let title = result["title"] else { return nil }
            return call("propose", ["title": title])
        case "propose" where path != nil && result["status"] == "pending":
            return call("await_review", ["max_wait_seconds": 3])
        case "await_review" where result["status"] == "adopted" && result["seq"] == 3:
            return path.map { call("export_video", ["path": .string($0)]) }
        case "export_video" where result["bytes"]?.intValue ?? 0 > 0:
            return reply("口播已导出")
        default: return nil
        }
    }
}
