// 转写服务（S11）：Agent 的 transcribe、read_transcript 经 `TranscriptProvider`（Agent/Transcripts.swift）接到这里。
// - 按需：只转点名的素材。排一条队，一次只起一个工作进程（Workers 的 Transcriber，转完就退，不变量第 3 条）；
//   换作品、回首页时取消在转的、清掉队，被取消的那个进程回收了才起下一个。
// - 文字稿在作品目录的 transcripts/<指纹>.json（Workers 的 TranscriptStore 读写），不进日志：它不是工程的改动，
//   跟渲染缓存一样能重建（第 4 条管的是工程）。
// - 读之前用内核的 AssetCheck 在素材的门上核对原片还是登记的那个（素材判定只此一处，第 8 条）；不是就报原片变了。
// - 读过的文字稿留在内存里（最近 8 份），read_transcript 翻页不再读文件、不再排序（第 1 条）。
// - transcribe 的 wait 只决定什么时候回状态，对错不靠它（第 6 条）。
// - 转写环境（Python、模型、FFmpeg、转写脚本）不进安装包，由作品库目录里的 transcription.json 指过去。
import Agent
import Combine
import Foundation
import Kernel
import Workers

final class TranscriptionService: TranscriptProvider, @unchecked Sendable {
    /// 转一条：原片、作品目录、进度（转到的素材时间）、阶段 → 文字稿。应用里是 Transcriber，测试换成假的。
    typealias Run = @Sendable (URL, URL, @escaping @Sendable (Ticks) -> Void,
                               @escaping @Sendable (Transcriber.Stage) -> Void) async throws -> Transcript
    /// 读已有的文字稿（没有为 nil），不起进程。
    typealias Load = @Sendable (URL, URL) async throws -> Transcript?
    /// 装好等待者后启动计时；测试可以在启动时同步触发到期。
    typealias ScheduleDeadline = @Sendable (
        ContinuousClock.Instant, @escaping @Sendable () -> Void
    ) -> Task<Void, Never>

    /// 在转的那条到了哪个阶段（没在转、脚本没报为 nil）。应用里只有一个转写服务，助手面板看 `appStages`；测试各用各的。
    typealias Stages = CurrentValueSubject<Transcriber.Stage?, Never>
    nonisolated(unsafe) static let appStages = Stages(nil)

    static let cacheSize = 8
    private static let switched = "等的时候作品换了，这次的结果不作数；在现在打开的作品里重新调用"

    private struct Job {
        /// 素材指纹：文字稿按它存。
        let key: String
        let path: String
        let duration: Ticks
        let era: Int
    }

    private let gate: FileGate
    private let run: Run
    private let load: Load
    private let scheduleDeadline: ScheduleDeadline
    private let stages: Stages
    private let log: @Sendable (String) -> Void
    private let lock = NSLock()
    /// 打开的作品的目录；每换一次 `era` 加一，旧的结果不认。
    private var work: URL?
    private var era = 0
    private var queue: [Job] = []
    private var current: (job: Job, progress: Double, stage: Transcriber.Stage?, task: Task<Void, Never>)? {
        didSet { if oldValue?.stage != current?.stage { stages.send(current?.stage) } }
    }
    private var failures: [String: String] = [:]
    /// 最近用的在后。
    private var cache: [(key: String, transcript: SourceTranscript)] = []
    private var waiters: [UUID: CheckedContinuation<Bool, Never>] = [:]

    init(gate: FileGate, run: @escaping Run, load: @escaping Load,
         scheduleDeadline: @escaping ScheduleDeadline = TranscriptionService.startDeadline,
         stages: Stages = TranscriptionService.appStages,
         log: @escaping @Sendable (String) -> Void = {
             FileHandle.standardError.write(Data("剪辑Agent：\($0)\n".utf8))
         }) {
        self.gate = gate
        self.run = run
        self.load = load
        self.scheduleDeadline = scheduleDeadline
        self.stages = stages
        self.log = log
    }

    /// 应用里用的：每转一条时读一次作品库目录里的 transcription.json（装好环境不用重开应用）。
    convenience init(gate: FileGate, library: String) {
        self.init(gate: gate, run: { media, work, progress, stage in
            let configuration = try TranscriptionSetup.configuration(library: library)
            return try await Transcriber(configuration: configuration)
                .transcribe(media, in: work, progress: progress, stage: stage).transcript
        }, load: { media, work in try await Transcriber.cachedTranscript(for: media, in: work) })
    }

    /// 换作品（nil 是回首页）：取消在转的，清掉队、失败记录和内存里的文字稿，在等的都回。
    func attach(_ directory: URL?) {
        let wake = lock.withLock {
            era += 1
            work = directory
            current?.task.cancel()
            current?.stage = nil  // 等它回收的这段时间，面板上不留上一个作品的阶段
            queue.removeAll()
            failures.removeAll()
            cache.removeAll()
            defer { waiters.removeAll() }
            return Array(waiters.values)
        }
        wake.forEach { $0.resume(returning: true) }
    }

    // MARK: TranscriptProvider

    func reader() -> @Sendable (Asset) async -> TranscriptState {
        let era = lock.withLock { self.era }
        return { await self.inspect($0, era: era).state }
    }

    func state(of asset: Asset) async -> TranscriptState { await reader()(asset) }

    func transcription() -> @Sendable ([Asset], Duration) async -> [TranscriptState] {
        let era = lock.withLock { self.era }
        return { await self.transcribe($0, wait: $1, era: era) }
    }

    /// 整个请求绑在 `era` 那个作品上：中途换了作品，已经看过的不排（`enqueue` 核对代次），没看的不再看。
    private func transcribe(_ assets: [Asset], wait: Duration, era: Int) async -> [TranscriptState] {
        for asset in assets {
            let same = lock.withLock {
                guard !Task.isCancelled, era == self.era else { return false }
                failures.removeValue(forKey: asset.fingerprint)  // 失败过的重排
                return true
            }
            guard same else { break }
            let seen = await inspect(asset, era: era)
            guard case .none = seen.state, let path = seen.path else { continue }
            enqueue(Job(key: asset.fingerprint, path: path, duration: asset.media.duration, era: era))
        }
        if Task.isCancelled { return assets.map { _ in .failed("已取消") } }
        if lock.withLock({ era != self.era }) {
            return assets.map { _ in .failed("排的时候作品换了，没有排；在现在打开的作品里重新调用") }
        }
        if wait > .zero { await settle(Set(assets.map(\.fingerprint)), era: era, deadline: ContinuousClock.now + wait) }
        var states: [TranscriptState] = []
        for asset in assets { states.append(await inspect(asset, era: era).state) }
        return states
    }

    // MARK: 看

    /// 素材在 `era` 那个作品里此刻的状态；没转写过时带上核对过的原片路径（排队用）。作品已经换了就不看，看的途中换了
    /// 不返回看到的。
    private func inspect(_ asset: Asset, era: Int) async -> (state: TranscriptState, path: String?) {
        let seen = await look(asset, era: era)
        return lock.withLock { era == self.era } ? seen : (.failed(Self.switched), nil)
    }

    private func look(_ asset: Asset, era: Int) async -> (state: TranscriptState, path: String?) {
        let key = asset.fingerprint
        let (work, same, known) = lock.withLock { (self.work, era == self.era, pending(key)) }
        guard same else { return (.none, nil) }
        guard !Task.isCancelled else { return (.failed("已取消"), nil) }
        if let known { return (known, nil) }
        guard let work else { return (.failed("先在剪辑 Agent 里打开一个作品"), nil) }
        let status = (try? await gate.value { AssetCheck.status(asset) }.get()) ?? .missing(explanation: "读不了原片")
        guard let path = status.usablePath else {
            // 内核的原因里可能带书签找到的路径：这里不带（结果会发给模型，路径要按同意范围）。
            if case .changed = status { return (.unavailable("原片变了（不是登记的那个文件），先请用户重新关联"), nil) }
            return (.unavailable("原片找不到了，先请用户重新关联"), nil)
        }
        if let hit = lock.withLock({ cached(key) }) { return (.ready(hit), path) }
        do {
            guard let transcript = try await load(URL(fileURLWithPath: path), work) else { return (.none, path) }
            let source = SourceTranscript(transcript)
            lock.withLock { if era == self.era { remember(key, source) } }
            return (.ready(source), path)
        } catch {
            return (.failed(explain(error)), path)
        }
    }

    /// 在排、在转、失败过的（锁里调）。
    private func pending(_ key: String) -> TranscriptState? {
        if let c = current, c.job.era == era, c.job.key == key { return .running(progress: c.progress, stage: c.stage?.rawValue) }
        if queue.contains(where: { $0.key == key }) { return .queued }
        return failures[key].map { .failed($0) }
    }

    /// 锁里调。
    private func cached(_ key: String) -> SourceTranscript? {
        guard let i = cache.firstIndex(where: { $0.key == key }) else { return nil }
        let hit = cache.remove(at: i)
        cache.append(hit)
        return hit.transcript
    }

    /// 锁里调。
    private func remember(_ key: String, _ transcript: SourceTranscript) {
        cache.removeAll { $0.key == key }
        cache.append((key, transcript))
        if cache.count > Self.cacheSize { cache.removeFirst(cache.count - Self.cacheSize) }
    }

    // MARK: 转

    private func enqueue(_ job: Job) {
        lock.withLock {
            guard !Task.isCancelled, job.era == era, pending(job.key) == nil else { return }
            queue.append(job)
            kick()
        }
    }

    /// 空着就起下一条（锁里调：起的任务要等锁放开才能报完，`current` 一定先记上）。被取消的那条回收了才空出来。
    private func kick() {
        guard current == nil, let work, !queue.isEmpty else { return }
        let job = queue.removeFirst()
        let run = self.run
        let task = Task.detached { [self] in
            let result: Result<Transcript, any Error>
            do {
                result = .success(try await run(URL(fileURLWithPath: job.path), work,
                                                { self.progress(job, $0) }, { self.enter(job, $0) }))
            } catch {
                result = .failure(error)
            }
            finish(job, result)
        }
        current = (job, 0, nil, task)
    }

    private func progress(_ job: Job, _ ticks: Ticks) {
        lock.withLock {
            guard job.era == era, let c = current, c.job.era == era, c.job.key == job.key, job.duration > 0 else { return }
            current?.progress = min(1, max(0, Double(ticks) / Double(job.duration)))
        }
    }

    private func enter(_ job: Job, _ stage: Transcriber.Stage) {
        lock.withLock {
            guard job.era == era, let c = current, c.job.era == era, c.job.key == job.key else { return }
            current?.stage = stage
        }
    }

    private func finish(_ job: Job, _ result: Result<Transcript, any Error>) {
        let done = (try? result.get()).map(SourceTranscript.init)
        var reason: String?
        if case .failure(let e) = result, !(e is CancellationError) { reason = explain(e) }
        let wake = lock.withLock {
            current = nil
            if job.era == era {
                if let done {
                    remember(job.key, done)
                } else if let reason {
                    failures[job.key] = reason
                }
            }
            kick()
            defer { waiters.removeAll() }
            return Array(waiters.values)
        }
        wake.forEach { $0.resume(returning: true) }
    }

    /// 给用户和模型的话只看错误类型，是写死的整句，不拼任何运行时文字；原文只写到本机的标准错误，一次失败一行。
    private func explain(_ error: any Error) -> String {
        log("转写没成功：\(error)")
        return switch error as? TranscriptionError {
        case .configuration: "转写环境没配好或缺文件，请用户在设置的「转写环境」里点「选择转写环境文件夹…」重新选择"
        case .worker: "转写进程出错，这次没转完，可以再试一次；还不行就请用户检查转写环境"
        case .killed: "转写进程被系统终止，这次没转完，可以再试一次；还不行就请用户检查转写环境（转写时不能联网）"
        case .cache: "文字稿读不出来或存不下来，再试也一样；请用户看看磁盘是不是满了、作品文件夹能不能写"
        case .sourceChanged: "转写过程中原片已变动，请重新转写。"
        case nil: "转写没成功，可以再试一次"
        }
    }

    // MARK: 等

    static func startDeadline(_ deadline: ContinuousClock.Instant,
                              expire: @escaping @Sendable () -> Void) -> Task<Void, Never> {
        Task {
            do { try await Task.sleep(until: deadline) } catch { return }
            expire()
        }
    }

    /// 等到这些素材都不在排、不在转，或者到时、换了作品。每转完一条（或换作品）醒一次再看。
    private func settle(_ keys: Set<String>, era: Int, deadline: ContinuousClock.Instant) async {
        while !Task.isCancelled, ContinuousClock.now < deadline {
            let id = UUID()
            let recheck = await withTaskCancellationHandler {
                var timer: Task<Void, Never>?
                let recheck = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                    let registered = lock.withLock {
                        guard !Task.isCancelled, era == self.era,
                              keys.contains(where: { k in pending(k).map(Self.isBusy) ?? false }) else { return false }
                        waiters[id] = c
                        return true
                    }
                    guard registered else {
                        c.resume(returning: false)
                        return
                    }
                    // 先登记再启动；到期也先在同一把锁下领走等待者。
                    timer = scheduleDeadline(deadline) { [weak self] in
                        self?.stopWaiting(id)
                    }
                }
                timer?.cancel()
                return recheck
            } onCancel: {
                self.stopWaiting(id)
            }
            if !recheck { return }
        }
    }

    /// 在等的调用有几个（测试确认已经在等了再放行）。
    var waiting: Int { lock.withLock { waiters.count } }

    private static func isBusy(_ s: TranscriptState) -> Bool {
        switch s {
        case .queued, .running: return true
        default: return false
        }
    }

    private func stopWaiting(_ id: UUID) {
        lock.withLock { waiters.removeValue(forKey: id) }?.resume(returning: false)
    }
}

extension Transcriber.Stage {
    /// 界面上的说法。
    var title: String {
        switch self {
        case .checking: "校验模型"
        case .preparing: "准备"
        case .recognizing: "识别"
        case .saving: "保存"
        }
    }
}

extension SourceTranscript {
    /// Workers 的文字稿换成 Agent 的：句子里的词接成一串，句子记下标范围；逐词的可靠性、没被词盖住的说话、静音照搬。
    convenience init(_ transcript: Transcript) {
        var words: [Word] = []
        var sentences: [Sentence] = []
        for s in transcript.segments {
            let first = words.count
            words += s.words.map { Word(text: $0.text, start: $0.start, end: $0.end, confidence: $0.confidence, trusted: $0.trusted) }
            sentences.append(Sentence(text: s.text, words: first..<words.count))
        }
        self.init(words: words, sentences: sentences, uncovered: transcript.uncovered.map { $0.start..<$0.end },
                  silences: transcript.silences.map { $0.start..<$0.end })
    }
}

/// 转写环境：不进安装包。作品库目录里的 transcription.json 写四个绝对路径：python（装好依赖的解释器）、
/// models（模型目录）、ffmpeg、worker（native/Workers/Transcribe）。
enum TranscriptionSetup {
    static let fileName = "transcription.json"
    private struct Paths: Codable { let python, models, ffmpeg, worker: String }

    static func save(folder: URL, library: String) throws {
        func path(_ name: String) -> String { folder.appendingPathComponent(name).path }
        let p = Paths(python: path("venv/bin/python"), models: path("models"), ffmpeg: path("ffmpeg"), worker: path("worker"))
        let fm = FileManager.default
        func isFile(_ file: String) -> Bool {
            var directory: ObjCBool = false
            return fm.fileExists(atPath: file, isDirectory: &directory) && !directory.boolValue
        }
        var models: ObjCBool = false
        var missing: [String] = []
        if !isFile(p.python) || !fm.isExecutableFile(atPath: p.python) { missing.append("可执行的 venv/bin/python") }
        if !fm.fileExists(atPath: p.models, isDirectory: &models) || !models.boolValue { missing.append("models 文件夹") }
        if !isFile(p.ffmpeg) || !fm.isExecutableFile(atPath: p.ffmpeg) { missing.append("可执行的 ffmpeg") }
        for file in ["worker/run.py", "worker/worker.py", "worker/offline.py"] where !isFile(path(file)) { missing.append(file) }
        guard missing.isEmpty else {
            throw TranscriptionError.configuration("转写环境缺少：" + missing.joined(separator: "、"))
        }
        let config = URL(fileURLWithPath: library, isDirectory: true).appendingPathComponent(fileName)
        try JSONEncoder().encode(p).write(to: config, options: .atomic)
    }

    static func configuration(library: String) throws -> Transcriber.Configuration {
        let file = (library as NSString).appendingPathComponent(fileName)
        guard let data = FileManager.default.contents(atPath: file) else {
            throw TranscriptionError.configuration("没装转写环境：作品库目录里没有 \(fileName)（写 python、models、ffmpeg、"
                                                   + "worker 四个路径，见 native/README.md「口播转写」）")
        }
        guard let p = try? JSONDecoder().decode(Paths.self, from: data) else {
            throw TranscriptionError.configuration("\(fileName) 要有 python、models、ffmpeg、worker 四个路径：\(file)")
        }
        return .init(python: URL(fileURLWithPath: p.python), models: URL(fileURLWithPath: p.models),
                     workerDirectory: URL(fileURLWithPath: p.worker), ffmpeg: URL(fileURLWithPath: p.ffmpeg))
    }
}
