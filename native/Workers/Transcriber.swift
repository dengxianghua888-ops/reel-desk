import Foundation
import Kernel

public enum TranscriptionError: LocalizedError, Equatable, Sendable {
    case configuration(String)
    case worker(String)
    /// 工作进程被系统终止（SIGKILL）。
    case killed
    case cache(String)
    case sourceChanged

    public var errorDescription: String? {
        switch self {
        case .configuration(let detail), .worker(let detail), .cache(let detail): detail
        case .killed: "ANALYSIS_WORKER_KILLED：转写工作进程被系统终止。转写不能联网，原生依赖尝试联网时系统会终止工作进程。"
        case .sourceChanged: "转写过程中原片已变动，请重新转写。"
        }
    }
}

public struct Transcriber: Sendable {
    /// 转到哪一步。前三个由工作进程随 progress 行报（旧脚本不报），saving 由这边在落盘前报。
    public enum Stage: String, Sendable { case checking, preparing, recognizing, saving }

    public struct Configuration: Sendable {
        public let python: URL
        public let models: URL
        public let workerDirectory: URL
        public let ffmpeg: URL

        public init(python: URL, models: URL, workerDirectory: URL, ffmpeg: URL) {
            self.python = python
            self.models = models
            self.workerDirectory = workerDirectory
            self.ffmpeg = ffmpeg
        }
    }

    public struct Result: Sendable {
        public let transcript: Transcript
        /// Python 工作进程用 getrusage(RUSAGE_SELF) 测得的峰值常驻内存，单位字节。命中缓存时为 nil。
        public let workerPeakRSSBytes: Int?
    }

    private let command: WorkerCommand
    private let offlineGuard: URL?

    public init(configuration: Configuration) {
        offlineGuard = configuration.workerDirectory.appendingPathComponent("offline.py")
        command = WorkerCommand(executable: configuration.python.path,
            arguments: ["-B", "-E", "-s", "-S", "-u", "-X", "utf8", configuration.workerDirectory.appendingPathComponent("run.py").path,
                        "--models", configuration.models.path, "--ffmpeg", configuration.ffmpeg.path])
    }

    init(command: WorkerCommand) {
        self.command = command
        offlineGuard = nil
    }

    /// 只读已有文字稿。此入口可以在 Python 或模型缺席时使用。
    public static func cachedTranscript(for media: URL, in work: URL) async throws -> Transcript? {
        try await background { lifetime in
            try lifetime.checkCancellation()
            let identity = try FileIdentity.read(media.path)
            let result = try TranscriptStore(work: work, identity: identity).read(checkCancellation: lifetime.checkCancellation)
            try Self.checkSource(identity, lifetime: lifetime)
            return result
        }
    }

    /// 用调用方核对过的素材身份读取本代的缓存。重开同一目录也需另取授权。
    public static func cachedTranscript(for identity: FileIdentity, using access: TranscriptReadAccess) async throws -> Transcript? {
        try await access.read {
            try await background { lifetime in
                try lifetime.checkCancellation()
                let store = TranscriptStore(work: access.work, identity: identity)
                return try store.read(access: access, checkCancellation: lifetime.checkCancellation)
            }
        }
    }

    /// progress 从工作队列传入素材时间，stage 是换到的阶段。返回前会回收进程并落盘文字稿。
    public func transcribe(_ media: URL, in work: URL,
                           progress: @escaping @Sendable (Ticks) -> Void = { _ in },
                           stage: @escaping @Sendable (Stage) -> Void = { _ in }) async throws -> Result {
        try await Self.background { lifetime in
            try lifetime.checkCancellation()
            let identity = try FileIdentity.read(media.path)
            let store = TranscriptStore(work: work, identity: identity)
            if let cached = try store.read(checkCancellation: lifetime.checkCancellation) {
                try Self.checkSource(identity, lifetime: lifetime)
                return Result(transcript: cached, workerPeakRSSBytes: nil)
            }
            guard FileManager.default.isExecutableFile(atPath: command.executable) else {
                throw TranscriptionError.configuration("找不到已安装的分析 Python：\(command.executable)")
            }
            if let offlineGuard, !FileManager.default.isReadableFile(atPath: offlineGuard.path) {
                throw TranscriptionError.configuration("转写环境缺少 offline.py。请更新整个 worker 文件夹（native/Workers/Transcribe）。")
            }
            let scratch = try Self.makeScratch()
            defer { try? FileManager.default.removeItem(at: scratch) }
            let transcript = try run(media: media, identity: identity, scratch: scratch, lifetime: lifetime,
                                     progress: progress, stage: stage)
            stage(.saving)
            try Self.checkSource(identity, lifetime: lifetime)
            try store.save(transcript.transcript) { try Self.checkSource(identity, lifetime: lifetime) }
            return transcript
        }
    }

    private static func checkSource(_ original: FileIdentity, lifetime: WorkerLifetime) throws {
        try lifetime.checkCancellation()
        guard let current = try? FileIdentity.read(original.path), current.size == original.size,
              current.modified == original.modified, current.fingerprint == original.fingerprint else {
            throw TranscriptionError.sourceChanged
        }
        try lifetime.checkCancellation()
    }

    private func run(media: URL, identity: FileIdentity, scratch: URL, lifetime: WorkerLifetime,
                     progress: (Ticks) -> Void, stage: (Stage) -> Void) throws -> Result {
        var request = try JSONEncoder().encode(Request(media: media.path, scratch: scratch.path))
        request.append(10)
        var response = Response()
        let (exit, stderr) = try WorkerProcess.run(command, request: request, scratch: scratch, lifetime: lifetime) {
            try response.consume($0, progress: progress, stage: stage)
        }
        if let detail = response.error { throw TranscriptionError.worker(detail) }
        if exit.signal == SIGKILL { throw TranscriptionError.killed }
        guard exit.success else {
            throw TranscriptionError.worker("转写工作进程失败（\(exit.description)）\(stderr.isEmpty ? "" : "：\(stderr)")")
        }
        guard let peak = response.workerPeakRSSBytes else { throw TranscriptionError.worker("转写工作进程退出前没有发送完成行") }
        let transcript = Transcript(identity: identity, segments: response.sentences.finish(), timingTrusted: response.timingTrusted,
                                    uncovered: response.uncovered, silences: response.silences)
        return Result(transcript: transcript, workerPeakRSSBytes: peak)
    }

    private static func background<Value: Sendable>(
        _ body: @escaping @Sendable (WorkerLifetime) throws -> Value
    ) async throws -> Value {
        let lifetime = WorkerLifetime()
        return try await withTaskCancellationHandler {
            // 同步 I/O 仍在后台队列。保留原 Swift 任务，让 FileIdentity 的各段采样能观察到取消。
            try await withTaskExecutorPreference(DispatchQueue.global(qos: .utility)) {
                try Task.checkCancellation()
                do {
                    let value = try body(lifetime)
                    try Task.checkCancellation()
                    return value
                } catch {
                    try Task.checkCancellation()
                    throw error
                }
            }
        } onCancel: {
            lifetime.cancel()
        }
    }

    private static func makeScratch() throws -> URL {
        let base = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory
        let path = base.appendingPathComponent("editing-agent.XXXXXXXX")
        var bytes = path.path.utf8CString
        let created = bytes.withUnsafeMutableBufferPointer { mkdtemp($0.baseAddress!) != nil }
        guard created else { throw TranscriptionError.worker("建不了转写临时目录") }
        return URL(fileURLWithPath: String(decoding: bytes.dropLast().map { UInt8(bitPattern: $0) }, as: UTF8.self),
                   isDirectory: true)
    }

    private struct Request: Encodable {
        let media: String
        let scratch: String
    }
}

private struct Response {
    var sentences = SentenceBuilder()
    /// 只当诊断：有一块整块不可靠、或有一个词不可靠就为 false。
    var timingTrusted = true
    var uncovered: [Transcript.Span] = []
    var silences: [Transcript.Span] = []
    var workerPeakRSSBytes: Int?
    var error: String?
    private var completed: Ticks = 0
    private var previousEnd: Ticks = 0
    private var stage: Transcriber.Stage?

    mutating func consume(_ line: Data, progress: (Ticks) -> Void, stage report: (Transcriber.Stage) -> Void) throws {
        guard workerPeakRSSBytes == nil, error == nil, let frame = try? JSONDecoder().decode(Frame.self, from: line) else {
            throw TranscriptionError.worker("转写工作进程输出了无效的 JSON 行")
        }
        switch frame.kind {
        case "progress":
            let ticks = try Self.ticks(frame.seconds)
            guard ticks >= completed else { throw TranscriptionError.worker("转写进度倒退") }
            completed = ticks
            progress(ticks)
            if let next = frame.stage.flatMap(Transcriber.Stage.init), next != stage {
                stage = next
                report(next)
            }
        case "chunk":
            guard let items = frame.items else { throw TranscriptionError.worker("转写块缺少词列表") }
            timingTrusted = timingTrusted && (frame.timingTrusted ?? true)
            try Self.add(frame.uncovered, to: &uncovered, "没被词盖住的说话")
            try Self.add(frame.silences, to: &silences, "静音")
            for item in items {
                if item.start == nil && item.end == nil && item.confidence == nil {
                    timingTrusted = false
                    sentences.appendUntimed(item.text)
                    continue
                }
                let start = try Self.ticks(item.start)
                let end = try Self.ticks(item.end)
                guard let confidence = item.confidence, start < end, (0...1).contains(confidence) else {
                    throw TranscriptionError.worker("转写词的时间或置信度不合法")
                }
                // 延续旧版的重叠容差，包含窗口交界。
                let overlaps = start < previousEnd - TimeBase.perSecond / 20
                // 显示的文字只是去掉了首尾空白的还算对得上；对不上的（识别出的词在整段文字里找不到）不可靠。
                let matches = item.displayText.map { $0 == item.text.trimmingCharacters(in: .whitespacesAndNewlines) } ?? true
                let trusted = item.trusted == true && !overlaps && matches
                if !trusted { timingTrusted = false }
                previousEnd = end
                sentences.append(.init(text: item.text, start: start, end: end, confidence: confidence, trusted: trusted),
                                 displayText: item.displayText)
            }
        case "done":
            guard let peak = frame.peakRSSBytes, peak > 0 else { throw TranscriptionError.worker("工作进程没有报告峰值内存") }
            workerPeakRSSBytes = peak
        case "error": error = "\(frame.code ?? "ANALYSIS_WORKER_FAILED")：\(frame.message ?? "转写失败")"
        default: throw TranscriptionError.worker("未知的转写工作进程消息：\(frame.kind)")
        }
    }

    /// 一块报的区间接到 `spans` 后面：各块按先后来，块里按起点升序；相接、交叠的并起来（跨块交界的静音两块各报一半）。
    private static func add(_ more: [Frame.Span]?, to spans: inout [Transcript.Span], _ what: String) throws {
        for span in more ?? [] {
            let start = try ticks(span.start), end = try ticks(span.end)
            guard start < end, start >= (spans.last?.start ?? 0) else {
                throw TranscriptionError.worker("\(what)区间不合法或倒退")
            }
            if let last = spans.last, start <= last.end {
                spans[spans.count - 1] = .init(start: last.start, end: max(last.end, end))
            } else {
                spans.append(.init(start: start, end: end))
            }
        }
    }

    private static func ticks(_ seconds: Double?) throws -> Ticks {
        if let seconds, seconds >= 0, let ticks = Ticks(exactly: (seconds * Double(TimeBase.perSecond)).rounded()) {
            return ticks
        }
        throw TranscriptionError.worker("转写工作进程返回了不合法的素材时间")
    }

    private struct Frame: Decodable {
        struct Item: Decodable {
            let text: String
            let start: Double?
            let end: Double?
            let confidence: Double?
            let displayText: String?
            /// 工作器判这个词所在的那段识别结果可靠。
            let trusted: Bool?
        }
        struct Span: Decodable {
            let start: Double?
            let end: Double?
        }
        let kind: String
        var items: [Item]?
        /// 这一块里没被词盖住的说话、静音（素材秒）。
        var uncovered: [Span]?
        var silences: [Span]?
        var timingTrusted: Bool?
        var peakRSSBytes: Int?
        var seconds: Double?
        var stage: String?
        var code: String?
        var message: String?
    }
}
