import Foundation
import Kernel
import Testing
@testable import Workers

private struct Fixture {
    let root: URL
    let media: URL
    let project: URL
    let marker: URL

    init() throws {
        let temp = try #require(ProcessInfo.processInfo.environment["TMPDIR"])
        root = URL(fileURLWithPath: temp, isDirectory: true).appendingPathComponent(UUID().uuidString)
        media = root.appendingPathComponent("source.dat")
        project = root.appendingPathComponent("work")
        marker = root.appendingPathComponent("runs")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try Data("source bytes".utf8).write(to: media)
    }

    func clean() { try? FileManager.default.removeItem(at: root) }

    func transcriber(_ mode: String = "normal") -> Transcriber {
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/worker_fixture.py")
        return Transcriber(command: WorkerCommand(executable: "/usr/bin/python3",
                                                   arguments: ["-B", "-u", script.path, mode, marker.path]))
    }

    func sha256() throws -> String {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/shasum")
        process.arguments = ["-a", "256", media.path]
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
        return String(decoding: data, as: UTF8.self)
    }
}

@Test func progressTicksSentencesCacheAndOriginalSHA256() async throws {
    let f = try Fixture()
    defer { f.clean() }
    let before = try f.sha256()
    let progress = AsyncStream<Ticks>.makeStream()
    let result = try await f.transcriber().transcribe(f.media, in: f.project) {
        progress.continuation.yield($0)
    }
    progress.continuation.finish()
    var received: [Ticks] = []
    for await tick in progress.stream { received.append(tick) }
    #expect(received == [0, TimeBase.perSecond])
    #expect(result.workerPeakRSSBytes ?? 0 > 0)
    let transcript = result.transcript
    #expect(transcript.segments.map(\.text) == ["你好。", "再见！"])
    let word = try #require(transcript.segments.first?.words.first)
    #expect(word.start == TimeBase.perSecond / 4)
    #expect(word.end == TimeBase.perSecond / 2)
    #expect(word.confidence == 0.91)
    let identity = try FileIdentity.read(f.media.path)
    let cache = f.project.appendingPathComponent("transcripts/\(identity.fingerprint).json")
    let stored = try JSONDecoder().decode(Transcript.self, from: Data(contentsOf: cache))
    #expect(stored == transcript)
    let cached = try await f.transcriber("crash").transcribe(f.media, in: f.project)
    #expect(cached.transcript == transcript)
    #expect(cached.workerPeakRSSBytes == nil)
    #expect(try await Transcriber.cachedTranscript(for: f.media, in: f.project) == transcript)
    #expect(try String(contentsOf: f.marker, encoding: .utf8).split(separator: "\n").count == 1)
    #expect(try f.sha256() == before)

    try Data("new source bytes".utf8).write(to: f.media)
    #expect(try await Transcriber.cachedTranscript(for: f.media, in: f.project) == nil)
    _ = try await f.transcriber().transcribe(f.media, in: f.project)
    #expect(try String(contentsOf: f.marker, encoding: .utf8).split(separator: "\n").count == 2)
}

/// 工作进程随 progress 行报阶段，重复的、不认识的不报；旧脚本不报阶段，照样转完，只有落盘这一步。
@Test func stagesArriveInOrderAndOldScriptsStillFinish() async throws {
    for (mode, expected) in [("stages", [.checking, .preparing, .recognizing, .saving]), ("normal", [.saving])]
        as [(String, [Transcriber.Stage])] {
        let f = try Fixture()
        defer { f.clean() }
        let stages = AsyncStream<Transcriber.Stage>.makeStream()
        let result = try await f.transcriber(mode).transcribe(f.media, in: f.project, stage: { stages.continuation.yield($0) })
        stages.continuation.finish()
        var received: [Transcriber.Stage] = []
        for await stage in stages.stream { received.append(stage) }
        #expect(received == expected)
        #expect(result.transcript.segments.map(\.text) == ["你好。", "再见！"])
    }
}

@Test func cancellingFromProgressReachesTheOngoingRead() async throws {
    let f = try Fixture()
    defer { f.clean() }
    let before = try f.sha256()
    let request = Task {
        try await f.transcriber().transcribe(f.media, in: f.project) { _ in
            withUnsafeCurrentTask { $0?.cancel() }
        }
    }
    await #expect(throws: CancellationError.self) { _ = try await request.value }
    #expect(try await Transcriber.cachedTranscript(for: f.media, in: f.project) == nil)
    #expect(try f.sha256() == before)
}

@Test func cancellationKillsAndReapsWorker() async throws {
    let f = try Fixture()
    defer { f.clean() }
    let ready = AsyncStream<Void>.makeStream()
    let task = Task {
        try await f.transcriber("hang").transcribe(f.media, in: f.project) { _ in
            ready.continuation.yield(())
        }
    }
    defer { task.cancel() }
    var iterator = ready.stream.makeAsyncIterator()
    _ = await iterator.next()
    ready.continuation.finish()
    let pid = try #require(Int32(String(contentsOf: f.marker, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
    let childFile = f.marker.deletingPathExtension().appendingPathExtension("child")
    let child = try #require(Int32(String(contentsOf: childFile, encoding: .utf8)))
    #expect(getpgid(child) == pid)
    task.cancel()
    await #expect(throws: CancellationError.self) { _ = try await task.value }
    #expect(kill(pid, 0) == -1 && errno == ESRCH)
    #expect(try await Transcriber.cachedTranscript(for: f.media, in: f.project) == nil)
}

@Test func workerCrashIncludesStatusAndStderr() async throws {
    let f = try Fixture()
    defer { f.clean() }
    do {
        _ = try await f.transcriber("crash").transcribe(f.media, in: f.project)
        Issue.record("worker crash returned success")
    } catch let error as TranscriptionError {
        #expect(error.localizedDescription.contains("71"))
        #expect(error.localizedDescription.contains("fixture decoder crashed"))
    }
    #expect(try await Transcriber.cachedTranscript(for: f.media, in: f.project) == nil)
}

@Test func spawnedWorkerHasOfflineFlagsAndNoProxyVariables() async throws {
    let f = try Fixture()
    defer { f.clean() }
    _ = try await f.transcriber("environment").transcribe(f.media, in: f.project)
}

@Test func nativeConnectCannotContinueInSpawnedWorker() async throws {
    let f = try Fixture()
    defer { f.clean() }
    do {
        _ = try await f.transcriber("native-network").transcribe(f.media, in: f.project)
        Issue.record("worker continued after native connect")
    } catch let error as TranscriptionError {
        #expect(error == .killed)
        #expect(error.localizedDescription.contains("ANALYSIS_WORKER_KILLED"))
        #expect(error.localizedDescription.contains("转写不能联网"))
    }
}

@Test func invalidFrameStopsStillRunningWorker() async throws {
    let f = try Fixture()
    defer { f.clean() }
    await #expect(throws: TranscriptionError.self) {
        _ = try await f.transcriber("bad-frame").transcribe(f.media, in: f.project)
    }
    let pid = try #require(Int32(String(contentsOf: f.marker, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
    #expect(kill(pid, 0) == -1 && errno == ESRCH)
}

@Test func changedSourceDoesNotPublishTranscript() async throws {
    let f = try Fixture()
    defer { f.clean() }
    await #expect(throws: TranscriptionError.sourceChanged) {
        _ = try await f.transcriber("mutate").transcribe(f.media, in: f.project)
    }
    #expect(!FileManager.default.fileExists(atPath: f.project.appendingPathComponent("transcripts").path))
}

@Test func recognizedTextWithoutWordTimesRemainsReadable() async throws {
    let f = try Fixture()
    defer { f.clean() }
    let result = try await f.transcriber("untimed").transcribe(f.media, in: f.project)
    let segment = try #require(result.transcript.segments.first)
    #expect(segment.text == "只识别到文字。")
    #expect(segment.words.isEmpty)
    #expect(segment.start == nil)
    #expect(!result.transcript.timingTrusted)
}

@Test func partiallyAlignedSentencePreservesAllTextAndTheAvailableWordTime() async throws {
    let f = try Fixture()
    defer { f.clean() }
    let result = try await f.transcriber("partial").transcribe(f.media, in: f.project)
    let segment = try #require(result.transcript.segments.first)
    #expect(result.transcript.segments.map(\.text) == ["甲乙。", "丙丁。", "你好。", "再见！"])
    #expect(segment.words.map(\.text) == ["甲"])
    #expect(segment.start == TimeBase.perSecond / 20)
    #expect(!result.transcript.timingTrusted)
    #expect(try await Transcriber.cachedTranscript(for: f.media, in: f.project) == result.transcript)
}

/// 可靠性逐词判：整块判为不可靠只当诊断，词带工作器给的 trusted；和前一个词交叠的、紧挨着一段没有词时点的话的
/// 不可靠；只有标点的没时点文字不碍事。
@Test func wordsCarryTheirOwnTrust() async throws {
    let f = try Fixture()
    defer { f.clean() }
    let untrusted = try await f.transcriber("untrusted").transcribe(f.media, in: f.project).transcript
    #expect(untrusted.segments.map(\.text) == ["甲，乙。", "你好。", "再见！", "丙丁。"])
    #expect(untrusted.segments.map { $0.words.map(\.trusted) } == [[true, false], [true], [true], [true, false]])
    #expect(!untrusted.timingTrusted)
    try FileManager.default.removeItem(at: f.project.appendingPathComponent("transcripts"))
    let partial = try await f.transcriber("partial").transcribe(f.media, in: f.project).transcript
    #expect(partial.segments.map { $0.words.map(\.trusted) } == [[false], [false], [true], [true]])
}

/// 没有标点的口播按停顿、按长度断句；各块的没被词盖住的说话、静音按先后并起来存进文字稿。
@Test func unpunctuatedSpeechSplitsOnPausesAndLength() async throws {
    let f = try Fixture()
    defer { f.clean() }
    let t = try await f.transcriber("pauses").transcribe(f.media, in: f.project).transcript
    #expect(t.segments.map(\.words.count) == [10, SentenceBuilder.maxWords, 5])
    #expect(t.segments.allSatisfy { $0.words.allSatisfy(\.trusted) } && t.timingTrusted)
    let s = TimeBase.perSecond / 10
    #expect(t.uncovered == [.init(start: 2 * s, end: 6 * s), .init(start: 50 * s, end: 55 * s)])
    #expect(t.silences == [.init(start: 10 * s, end: 17 * s), .init(start: 26 * s, end: 32 * s), .init(start: 60 * s, end: 63 * s)])
    #expect(try await Transcriber.cachedTranscript(for: f.media, in: f.project) == t)
}

/// 缓存只认指纹：只改了修改时间（拷贝、挪位置）还用；旧版本的文字稿当没有。
@Test func cacheMatchesTheFingerprintNotTheModificationTime() async throws {
    let f = try Fixture()
    defer { f.clean() }
    let transcript = try await f.transcriber().transcribe(f.media, in: f.project).transcript
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: f.media.path)
    #expect(try await Transcriber.cachedTranscript(for: f.media, in: f.project) == transcript)
    let identity = try FileIdentity.read(f.media.path)
    let file = TranscriptStore(work: f.project, identity: identity).file
    var old = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    old["version"] = 1
    try JSONSerialization.data(withJSONObject: old).write(to: file)
    #expect(try await Transcriber.cachedTranscript(for: f.media, in: f.project) == nil)
}

@Test func saveReplacesTheFileWithoutChangingAnExistingReader() throws {
    let f = try Fixture()
    defer { f.clean() }
    let identity = try FileIdentity.read(f.media.path)
    let store = TranscriptStore(work: f.project, identity: identity)
    try store.save(Transcript(identity: identity, segments: []))
    let previous = f.root.appendingPathComponent("previous.json")
    // A hard link retains the old inode even after the publish rename.
    try FileManager.default.linkItem(at: store.file, to: previous)
    let original = try Data(contentsOf: previous)
    let word = Transcript.Word(text: "新。", start: 0, end: 1, confidence: 1, trusted: true)
    let updated = Transcript(identity: identity, segments: [.init(words: [word])])
    #expect(throws: CancellationError.self) {
        try store.save(updated) { throw CancellationError() }
    }
    #expect(try Data(contentsOf: store.file) == original)
    try store.save(updated)
    #expect(try Data(contentsOf: previous) == original)
    #expect(try store.read() == updated)
    #expect(try FileManager.default.contentsOfDirectory(atPath: store.file.deletingLastPathComponent().path)
        == [store.file.lastPathComponent])
}

@Test func projectReadAccessReturnsSyntheticTranscript() async throws {
    let f = try Fixture()
    defer { f.clean() }
    let identity = try FileIdentity.read(f.media.path)
    let word = Transcript.Word(text: "合成稿。", start: 0, end: 1, confidence: 1, trusted: true)
    let transcript = Transcript(identity: identity, segments: [.init(words: [word])])
    try TranscriptStore(work: f.project, identity: identity).save(transcript)
    let access = try TranscriptReadAccess(work: f.project)
    #expect(try await Transcriber.cachedTranscript(for: identity, using: access) == transcript)
}

@Test func revokedReadCannotDeliverCompletedValue() async throws {
    let access = TranscriptReadAccess(work: URL(fileURLWithPath: "/"), directory: nil)
    await #expect(throws: CancellationError.self) {
        try await access.read {
            access.revoke()
            return "合成稿"
        }
    }
}
