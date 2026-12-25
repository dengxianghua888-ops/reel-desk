// 转写服务：转写进程换成假的（由测试放行），原片是外盘临时目录里的真文件（核对走内核的 AssetCheck）。核对：一次只转
// 一条、其余排队；进度是转到的素材时间除以时长；转好的留在内存里（最近 8 份）；失败带写死的原因、再点名就重排；原片变了先报；
// wait 到时就回、转完就回；换作品取消在转的、清掉队，被取消的回收了才起下一条。
import Agent
import Foundation
import Kernel
import Synchronization
import Testing
import Workers

/// 假的转写进程：每条等测试放行；记下起过哪些、同时最多几个在转、读过几次已有文字稿。
private final class FakeWorker: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [String: CheckedContinuation<Transcript, any Error>] = [:]
    private var cancelled = Set<String>()
    /// 这些被取消了也照样转完（取消和转完撞在一起）。
    var ignoresCancel = Set<String>()
    private var progress: [String: @Sendable (Ticks) -> Void] = [:]
    private var stages: [String: @Sendable (Transcriber.Stage) -> Void] = [:]
    private var running = 0
    private let starts = AsyncStream<String>.makeStream()
    private(set) var started: [String] = []
    private(set) var peak = 0
    private(set) var loads = 0
    /// 作品目录/文件名 → 已有的文字稿（转好的也记进它的作品目录，像落了盘）。
    private var stored: [String: Transcript] = [:]
    private var works: [String: URL] = [:]
    /// 设了就不等放行：起了就这样失败、读已有的文字稿就这样失败。
    var runError: (any Error)?
    var loadError: (any Error)?
    /// 设了就不等放行：起了就转好这一份，存进它的作品目录。
    var instant: Transcript?

    func store(_ name: String, in work: URL, _ t: Transcript) {
        lock.withLock { stored[work.appendingPathComponent(name).path] = t }
    }

    func run(_ media: URL, _ work: URL, _ report: @escaping @Sendable (Ticks) -> Void,
             _ stage: @escaping @Sendable (Transcriber.Stage) -> Void) async throws -> Transcript {
        let name = media.lastPathComponent
        if let runError { throw runError }
        if let instant {
            lock.withLock { started.append(name); stored[work.appendingPathComponent(name).path] = instant }
            return instant
        }
        lock.withLock { running += 1; peak = max(peak, running) }
        defer { lock.withLock { running -= 1 } }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                lock.withLock {
                    started.append(name)
                    progress[name] = report
                    stages[name] = stage
                    works[name] = work
                    if cancelled.contains(name) { c.resume(throwing: CancellationError()) } else { waiting[name] = c }
                    starts.continuation.yield(name)
                }
            }
        } onCancel: {
            lock.withLock { () -> CheckedContinuation<Transcript, any Error>? in
                guard !ignoresCancel.contains(name) else { return nil }
                cancelled.insert(name)
                return waiting.removeValue(forKey: name)
            }?.resume(throwing: CancellationError())
        }
    }

    /// 下一次读这个文件的已有文字稿时先停住，等 `releaseLoad`（只停一次）。
    private var holds = Set<String>()
    private var held: [String: CheckedContinuation<Void, Never>] = [:]
    private let heldLoad = AsyncStream<String>.makeStream()

    func holdNextLoad(_ name: String) { lock.withLock { _ = holds.insert(name) } }

    func load(_ media: URL, _ work: URL) async throws -> Transcript? {
        if let loadError { throw loadError }
        let name = media.lastPathComponent
        if lock.withLock({ holds.remove(name) != nil }) {
            await withCheckedContinuation { c in
                lock.withLock { held[name] = c; heldLoad.continuation.yield(name) }
            }
        }
        return lock.withLock {
            loads += 1
            return stored[work.appendingPathComponent(name).path]
        }
    }

    func releaseLoad(_ name: String) { lock.withLock { held.removeValue(forKey: name) }?.resume() }

    func startEvents() -> AsyncStream<String>.Iterator { starts.stream.makeAsyncIterator() }
    func loadEvents() -> AsyncStream<String>.Iterator { heldLoad.stream.makeAsyncIterator() }

    func report(_ name: String, _ ticks: Ticks) { lock.withLock { progress[name] }?(ticks) }

    func enter(_ name: String, _ stage: Transcriber.Stage) { lock.withLock { stages[name] }?(stage) }

    func finish(_ name: String, _ result: Result<Transcript, any Error>) {
        lock.withLock {
            if case .success(let t) = result, let work = works[name] {
                stored[work.appendingPathComponent(name).path] = t
            }
            return waiting.removeValue(forKey: name)
        }?.resume(with: result)
    }
}

private func transcript(_ text: String) throws -> Transcript {
    let json = """
        {"version": 3, "fingerprint": "f", "sourceModified": 0, "timingTrusted": true, "uncovered": [], "silences": [], "segments": [
          {"words": [{"text": "\(text)", "start": 0, "end": 1000, "confidence": 0.9, "trusted": true}]}]}
        """
    return try JSONDecoder().decode(Transcript.self, from: Data(json.utf8))
}

private extension TranscriptionService {
    /// 直接叫服务的测试用：认作品和转写挨着做。
    func transcribe(_ assets: [Asset], wait: Duration) async -> [TranscriptState] { await transcription()(assets, wait) }
}

/// 工具来取 reader 的那一刻换作品。
private struct SwitchFirst: TranscriptProvider {
    let inner: TranscriptionService
    let then: @Sendable () -> Void
    func reader() -> @Sendable (Asset) async -> TranscriptState { then(); return inner.reader() }
    func state(of asset: Asset) async -> TranscriptState { await inner.state(of: asset) }
    func transcription() -> @Sendable ([Asset], Duration) async -> [TranscriptState] { inner.transcription() }
}

/// 端点交回工程以后、工具继续之前换作品。transcribe 读工程（source 填 project）只用到前两样，其余不接。
private struct SwitchAfterReading: CommandEndpoint {
    let inner: any CommandEndpoint
    let then: @Sendable () -> Void
    var commands: [CommandInfo] { inner.commands }
    func currentState() async -> (document: Document, seq: Int64, basis: String) { defer { then() }; return await inner.currentState() }
    var lastSeq: Int64 { get async { 0 } }
    var autoAdopt: Bool { get async { false } }
    func entries(after: Int64, limit: Int) async throws -> [JournalEntry] { [] }
    func performInDraft(name: String, params: Data, actor: String, requestKey: String?) async throws -> DraftReceipt { throw NoWorkOpen() }
    func performInDraft(_ commands: [(name: String, params: Data)], actor: String, basis: String,
                        request: ToolRequest?) async throws -> DraftReceipt? { nil }
    func toolReplay(actor: String, key: String, tool: String, arguments: String) async throws -> DraftReceipt? { nil }
    func undoInDraft(actor: String, requestKey: String?) async throws -> DraftReceipt? { nil }
    func redoInDraft(actor: String, requestKey: String?) async throws -> DraftReceipt? { nil }
    func openDraft(of actor: String) async -> Int64? { nil }
    func draft(_ id: Int64) async throws -> DraftView? { nil }
    func liveDrafts() async -> [DraftView] { [] }
    func propose(actor: String, title: String, requestKey: String?) async throws -> ProposeReceipt { throw NoWorkOpen() }
    func rebaseDraft(_ id: Int64, actor: String) async throws -> [DraftConflict] { [] }
    func discardDraft(_ id: Int64?, actor: String, request: ToolRequest?) async throws -> DraftReceipt? { nil }
    func draftChanges() -> AsyncStream<DraftChanges> { AsyncStream { $0.finish() } }
}

/// 等到条件成立（10 秒还不成立算失败，只是保护，不是固定的等）。
private func until(_ condition: () -> Bool) async {
    let give = ContinuousClock.now + .seconds(10)
    while !condition(), ContinuousClock.now < give { await Task.yield() }
}

private func said(_ s: TranscriptState) -> String {
    switch s {
    case .ready(let t): return "ready:" + t.words.map(\.text).joined()
    case .none: return "none"
    case .queued: return "queued"
    case .running(let p, let stage): return "running:\(p)" + (stage.map { ":" + $0 } ?? "")
    case .failed(let e): return "failed:" + e
    case .unavailable(let e): return "unavailable:" + e
    }
}

@Suite struct TranscriptionServiceTests {
    private let gate = FileGate(label: "素材", callbackQueue: DispatchQueue(label: "测试回调"))

    private func rig(
        _ files: [String], scheduleDeadline: @escaping TranscriptionService.ScheduleDeadline = TranscriptionService.startDeadline,
        stages: TranscriptionService.Stages = .init(nil), log: @escaping @Sendable (String) -> Void = { _ in }
    ) throws -> (TranscriptionService, FakeWorker, [Asset], URL) {
        let dir = try scratchDir()
        let assets = try files.enumerated().map { i, name in
            let f = try sample(name, bytes: 1000 + i, in: dir)
            return ImportAsset(id: "a\(i)", identity: try FileIdentity.read(f.path), media: eightSeconds).asset
        }
        let worker = FakeWorker()
        let service = TranscriptionService(gate: gate, run: { try await worker.run($0, $1, $2, $3) },
                                           load: { try await worker.load($0, $1) }, scheduleDeadline: scheduleDeadline,
                                           stages: stages, log: log)
        let work = dir.appendingPathComponent("作品")
        service.attach(work)
        return (service, worker, assets, work)
    }

    @Test func oneWorkerAtATimeWithProgressAndAMemoryOfTheLastEight() async throws {
        let (service, worker, assets, work) = try rig((0..<9).map { "第\($0)条.mov" })
        let (a, b) = (assets[0], assets[1])
        #expect(said(await service.state(of: a)) == "none" && worker.loads == 1)
        #expect(await service.transcribe([a, b], wait: .zero).map(said) == ["running:0.0", "queued"])
        var starts = worker.startEvents()
        #expect(await starts.next() == "第0条.mov")
        worker.report("第0条.mov", 4 * TimeBase.perSecond)  // 8 秒的素材转到 4 秒
        #expect(said(await service.state(of: a)) == "running:0.5")
        // 在等的那个转完就醒，不等到时。
        let t0 = ContinuousClock.now
        async let done = service.transcribe([a], wait: .seconds(20))
        await until { service.waiting == 1 }
        worker.finish("第0条.mov", .success(try transcript("你")))
        #expect(await done.map(said) == ["ready:你"])
        #expect(ContinuousClock.now - t0 < .seconds(10))
        #expect(said(await service.state(of: b)) == "running:0.0")
        #expect(await starts.next() == "第1条.mov")
        worker.finish("第1条.mov", .success(try transcript("好")))
        let t1 = ContinuousClock.now
        #expect(await service.transcribe([b], wait: .seconds(10)).map(said) == ["ready:好"])
        #expect(ContinuousClock.now - t1 < .seconds(5))  // 不在转的不等
        #expect(worker.peak == 1 && worker.started == ["第0条.mov", "第1条.mov"])

        // 转好的不再读文件；最近用过的 8 份留着，第 9 份进来时挤掉最久没用的。
        let loads = worker.loads
        #expect(said(await service.state(of: a)) == "ready:你" && worker.loads == loads)
        for (i, x) in assets.enumerated().dropFirst(2) {
            worker.store((x.path as NSString).lastPathComponent, in: work, try transcript("\(i)"))
        }
        for x in assets.dropFirst(2) { _ = await service.state(of: x) }  // 7 份新的 + 刚用过的 a = 8 份，挤掉 b
        #expect(worker.loads == loads + 7)
        #expect(said(await service.state(of: a)) == "ready:你" && worker.loads == loads + 7)
        #expect(said(await service.state(of: b)) == "ready:好" && worker.loads == loads + 8)
    }

    @Test func cancellingAWaitWakesTheCallerWithoutStoppingTheSharedWorker() async throws {
        let (service, worker, assets, _) = try rig(["一.mov"])
        let a = assets[0]
        let wait = Task { await service.transcribe([a], wait: .seconds(20)) }
        var starts = worker.startEvents()
        #expect(await starts.next() == "一.mov")
        await until { service.waiting == 1 }
        #expect(service.waiting == 1)
        wait.cancel()
        #expect(service.waiting == 0)
        #expect(await wait.value.map(said) == ["failed:已取消"])
        #expect(said(await service.state(of: a)) == "running:0.0")
        service.attach(nil)
    }

    /// wait 到时就回（转写照常进行）；失败带原因，再点名就重排。
    @Test func waitEndsAtTheDeadlineAndFailuresAreRetried() async throws {
        let (service, worker, assets, _) = try rig(["一.mov", "二.mov"])
        let (a, b) = (assets[0], assets[1])
        _ = await service.transcribe([a, b], wait: .zero)
        var starts = worker.startEvents()
        #expect(await starts.next() == "一.mov")
        let t0 = ContinuousClock.now
        #expect(await service.transcribe([a], wait: .milliseconds(200)).map(said) == ["running:0.0"])
        #expect(ContinuousClock.now - t0 >= .milliseconds(200))
        worker.finish("一.mov", .failure(TranscriptionError.configuration("没装转写环境")))
        #expect(await starts.next() == "二.mov")  // 一的结果记下了才起二
        #expect(said(await service.state(of: a))
                == "failed:转写环境没配好或缺文件，请用户在设置的「转写环境」里点「选择转写环境文件夹…」重新选择")
        #expect(await service.transcribe([a], wait: .zero).map(said) == ["queued"])
        worker.finish("二.mov", .success(try transcript("好")))
        #expect(await starts.next() == "一.mov")
        #expect(worker.started == ["一.mov", "二.mov", "一.mov"])
    }

    @Test func expiryAtTimerStartupWakesTheCaller() async throws {
        let fired = AsyncStream<Void>.makeStream()
        let returned = Mutex(false)
        let (service, worker, assets, _) = try rig(["一.mov"]) { _, expire in
            expire()  // 旧顺序下，这里发生在登记之前。
            fired.continuation.finish()
            return Task {}
        }
        defer { service.attach(nil) }
        let request = Task {
            let states = await service.transcribe(assets, wait: .seconds(20))
            returned.withLock { $0 = true }
            return states
        }
        var starts = worker.startEvents()
        #expect(await starts.next() == "一.mov")
        var firing = fired.stream.makeAsyncIterator()
        _ = await firing.next()
        await until { service.waiting > 0 || returned.withLock { $0 } }
        let returnedAtDeadline = returned.withLock { $0 }
        #expect(returnedAtDeadline)
        #expect(service.waiting == 0)
        if !returnedAtDeadline { request.cancel() }  // 旧顺序下清理丢失唤醒的请求。
        #expect(await request.value.map(said) == ["running:0.0"])
    }

    @Test func workerCompletionAndExpirySettleTheWaitOnce() async throws {
        let timers = AsyncStream<@Sendable () -> Void>.makeStream()
        let (service, worker, assets, _) = try rig(["一.mov", "二.mov"]) { _, expire in
            timers.continuation.yield(expire)
            return Task {}
        }
        defer { service.attach(nil) }
        _ = await service.transcribe(assets, wait: .zero)
        var starts = worker.startEvents()
        #expect(await starts.next() == "一.mov")
        let finished = try transcript("好")
        let request = Task { await service.transcribe([assets[0]], wait: .seconds(20)) }
        var firing = timers.stream.makeAsyncIterator()
        let expire = try #require(await firing.next())
        async let expiry: Void = expire()
        worker.finish("一.mov", .success(finished))
        await expiry
        let states = await request.value.map(said)
        #expect(states == ["running:0.0"] || states == ["ready:好"])
        #expect(await starts.next() == "二.mov")
        #expect(said(await service.state(of: assets[0])) == "ready:好")
        expire()  // 已经结算的等待者仍不会被晚到的回调恢复。
        #expect(service.waiting == 0)
    }

    /// 原片变了：先报，不读文字稿、不排队。
    @Test func aChangedOriginalIsReportedBeforeReading() async throws {
        let (service, worker, assets, _) = try rig(["口播.mov"])
        try Data("换了的内容".utf8).write(to: URL(fileURLWithPath: assets[0].path))
        let states = await service.transcribe(assets, wait: .zero)
        #expect(said(states[0]) == "unavailable:原片变了（不是登记的那个文件），先请用户重新关联")
        #expect(worker.loads == 0 && worker.started.isEmpty)
    }

    /// 换作品：在转的取消、队清掉；被取消的那条回收了才起下一条，同时只有一个在转。回首页以后说先打开作品。
    @Test func switchingWorksCancelsAndClearsTheQueue() async throws {
        let (service, worker, assets, work) = try rig(["一.mov", "二.mov"])
        let (a, b) = (assets[0], assets[1])
        _ = await service.transcribe([a, b], wait: .zero)
        var starts = worker.startEvents()
        #expect(await starts.next() == "一.mov")
        service.attach(work.appendingPathComponent("另一个"))
        #expect(said(await service.state(of: b)) == "none")  // 队清掉了
        #expect(said(await service.state(of: a)) == "none")  // 取消的没有结果
        _ = await service.transcribe([b], wait: .zero)
        #expect(await starts.next() == "二.mov")
        #expect(worker.peak == 1 && worker.started == ["一.mov", "二.mov"])
        service.attach(nil)
        #expect(said(await service.state(of: b)) == "failed:先在剪辑 Agent 里打开一个作品")
    }

    /// 一次点名几个素材，看到一半换了作品：剩下的不再看、不排进新作品（转好的会存进新作品的目录）。
    @Test func aRequestStaysWithTheWorkItStartedIn() async throws {
        let (service, worker, assets, work) = try rig(["一.mov", "二.mov"])
        worker.holdNextLoad("一.mov")
        async let request = service.transcribe(assets, wait: .zero)
        var loads = worker.loadEvents()
        #expect(await loads.next() == "一.mov")
        service.attach(work.appendingPathComponent("另一个"))
        worker.releaseLoad("一.mov")
        #expect(await request.map(said) == Array(repeating: "failed:排的时候作品换了，没有排；在现在打开的作品里重新调用", count: 2))
        #expect(worker.loads == 1)  // 二没再看
        #expect(said(await service.state(of: assets[1])) == "none")
        #expect(said(await service.state(of: assets[0])) == "none")
        #expect(worker.started.isEmpty)
    }

    private let switched = "failed:等的时候作品换了，这次的结果不作数；在现在打开的作品里重新调用"

    /// 等的途中换了作品：回「作品换了」，不拿新作品的目录去看旧素材（新作品里正好也有它的文字稿）。
    @Test func switchingWorksWhileWaitingDoesNotLookIntoTheNewWork() async throws {
        let (service, worker, assets, work) = try rig(["一.mov"])
        let other = work.appendingPathComponent("另一个")
        worker.store("一.mov", in: other, try transcript("别的"))
        let request = Task { await service.transcribe(assets, wait: .seconds(20)) }
        var starts = worker.startEvents()
        #expect(await starts.next() == "一.mov")
        await until { service.waiting == 1 }
        let loads = worker.loads
        service.attach(other)
        #expect(await request.value.map(said) == [switched])
        #expect(worker.loads == loads)
    }

    /// 单看状态，读到一半换了作品：读到的是上一个作品的，不返回。
    @Test func switchingWorksWhileReadingDoesNotReturnTheOldTranscript() async throws {
        let (service, worker, assets, work) = try rig(["一.mov"])
        worker.store("一.mov", in: work, try transcript("旧的"))
        worker.holdNextLoad("一.mov")
        async let state = service.state(of: assets[0])
        var held = worker.loadEvents()
        #expect(await held.next() == "一.mov")
        service.attach(work.appendingPathComponent("另一个"))
        worker.releaseLoad("一.mov")
        #expect(said(await state) == switched)
    }

    /// 甲、乙两个作品用同样两个原片（`assets`，各放一条在 v1 上），文字稿不一样（`stored` 为假就都没转过）；开着甲。
    private func twoWorks(
        stored: Bool = true, log: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> (tools: AgentTools, worker: FakeWorker, service: TranscriptionService, work: URL,
                       switchToB: @Sendable () -> Void) {
        let (service, worker, assets, work) = try rig(["一.mov", "二.mov"], log: log)
        let other = work.deletingLastPathComponent().appendingPathComponent("乙")
        var targets: [WorkEndpoint.Target] = []
        for (dir, text) in [(work, "甲"), (other, "乙")] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let engine = try Engine.open(dir.appendingPathComponent("工程.db").path)
            for (i, a) in assets.enumerated() {
                _ = try await engine.perform(ImportAsset(asset: a), actor: "user")
                _ = try await engine.perform(InsertClip(track: "v1", clip: Clip(
                    id: "c\(i)", asset: a.id, sourceIn: 0, sourceOut: TimeBase.perSecond, start: Ticks(i) * TimeBase.perSecond)),
                    actor: "user")
                if stored { worker.store((a.path as NSString).lastPathComponent, in: dir, try transcript(text)) }
            }
            targets.append(.init(id: text, name: text, engine: engine))
        }
        let endpoint = WorkEndpoint(), b = targets[1]
        endpoint.attach(targets[0])
        return (AgentTools(endpoint: endpoint, media: MediaHooks(transcripts: service)), worker, service, work,
                { endpoint.attach(b); service.attach(other) })
    }

    /// 一次工具调用只读一个作品：第一个素材读到一半换了作品，剩下的也回「作品换了」，不去新作品里看。
    @Test(arguments: ["read_transcript", "delete_words"])
    func oneCallNeverMixesTranscriptsOfTwoWorks(_ name: String) async throws {
        let (tools, worker, service, work, switchToB) = try await twoWorks()
        let read = try #require(await tools.call("read_transcript", arguments: [:], actor: "agent:测试"))
        #expect("\(read.content)".contains("甲") && worker.loads == 2)
        let basis = try #require(read.structured?["basis"])
        service.attach(work)  // 清掉内存里的，下面要重新读
        worker.holdNextLoad("一.mov")
        async let call = tools.call(name, arguments: name == "read_transcript" ? [:] : ["refs": ["c0#0", "c1#0"], "basis": basis],
                                    actor: "agent:测试")
        var held = worker.loadEvents()
        #expect(await held.next() == "一.mov")
        switchToB()
        worker.releaseLoad("一.mov")
        let text = "\(try #require(await call).content)"
        #expect(!text.contains("乙") && !text.contains("甲"))
        #expect(text.components(separatedBy: "作品换了").count == 3)  // 两个素材各说一次
        #expect(worker.loads == 3)  // 乙的没读
    }

    /// 读到甲的工程以后换成了乙：甲的素材不排、不转，乙的目录里没有它的文字稿。
    @Test func transcribeStaysWithTheWorkItReadTheDocumentFrom() async throws {
        let (tools, worker, service, work, switchToB) = try await twoWorks(stored: false)
        worker.instant = try transcript("甲的词")
        let switching = AgentTools(endpoint: SwitchAfterReading(inner: tools.endpoint, then: switchToB),
                                   media: MediaHooks(transcripts: service))
        let result = try #require(await switching.call("transcribe", arguments: ["source": "project", "wait": 20], actor: "agent:测试"))
        let text = "\(result.content)"
        #expect(!text.contains("done") && text.components(separatedBy: "作品换了").count == 3, "\(text)")  // 两个素材各说一次
        #expect(worker.started.isEmpty)
        let other = work.deletingLastPathComponent().appendingPathComponent("乙")
        for name in ["一.mov", "二.mov"] { #expect(try await worker.load(URL(fileURLWithPath: name), other) == nil) }
    }

    struct Failure: Sendable, CustomTestStringConvertible {
        let testDescription: String
        let error: any Error
        let sentence: String
    }

    private static let secret = "/Users/某人/片 库/a.json //opt/homebrew/ProbeLab/python /用户/小林/环境 %252FUsers%252Fprobe_alice"
    private static let failures = [
        Failure(testDescription: "配置", error: TranscriptionError.configuration("找不到已安装的分析 Python：\(secret)"),
                sentence: "转写环境没配好或缺文件，请用户在设置的「转写环境」里点「选择转写环境文件夹…」重新选择"),
        Failure(testDescription: "进程", error: TranscriptionError.worker("退出码 71：Traceback\n  File \(secret)"),
                sentence: "转写进程出错，这次没转完，可以再试一次；还不行就请用户检查转写环境"),
        Failure(testDescription: "被终止", error: TranscriptionError.killed,
                sentence: "转写进程被系统终止，这次没转完，可以再试一次；还不行就请用户检查转写环境（转写时不能联网）"),
        Failure(testDescription: "文字稿", error: TranscriptionError.cache("读不了 \(secret)"),
                sentence: "文字稿读不出来或存不下来，再试也一样；请用户看看磁盘是不是满了、作品文件夹能不能写"),
        Failure(testDescription: "原片变了", error: TranscriptionError.sourceChanged,
                sentence: "转写过程中原片已变动，请重新转写。"),
        Failure(testDescription: "陌生", error: NSError(domain: secret, code: 28, userInfo: [
            NSLocalizedDescriptionKey: secret, NSFilePathErrorKey: secret]), sentence: "转写没成功，可以再试一次"),
    ]

    /// 转的时候失败、读已有的文字稿失败：三个工具都只说这一类写死的那句，原文（路径、用户名、stderr）只进本机日志，
    /// 一次失败一行。
    @Test(arguments: failures, [false, true])
    func toolsSayOnlyTheFixedSentence(for failure: Failure, whileReading: Bool) async throws {
        let log = Mutex<[String]>([])
        let (tools, worker, _, _, _) = try await twoWorks(stored: false, log: { line in log.withLock { $0.append(line) } })
        let basis = try #require(await tools.call("read_transcript", arguments: [:], actor: "agent:测试")?.structured?["basis"])
        if whileReading { worker.loadError = failure.error } else { worker.runError = failure.error }
        for (name, arguments) in [("transcribe", ["wait": 20]), ("read_transcript", [:]),
                                  ("delete_words", ["refs": ["c0#0", "c1#0"], "basis": basis])] as [(String, [String: JSONValue])] {
            let result = try #require(await tools.call(name, arguments: arguments, actor: "agent:测试"))
            let text = try #require(result.content.first?["text"]?.stringValue)
            #expect(text.components(separatedBy: #""error":"\#(failure.sentence)""#).count == 3, "\(name)：\(text)")  // 两个素材各一句
            let sent = JSONValue.array(result.content + [result.structured ?? .null]).text
            for piece in ["某人", "片 库", "opt", "ProbeLab", "小林", "252F", "probe_alice", "Traceback"] {
                #expect(!sent.contains(piece), "\(name) 带出了 \(piece)")
            }
        }
        let lines = log.withLock { $0 }
        #expect(lines.count == (whileReading ? 8 : 2))  // 每转一条、每读一次各一行；transcribe 排之前和回之前各读一次
        #expect(lines.allSatisfy { $0 == "转写没成功：\(failure.error)" && !$0.contains("\n") })
    }

    /// 文字稿坏了：再点名也只会读到同一份、不排队，话里不能叫人重新转写。
    @Test func aBrokenTranscriptFileDoesNotAskForANewRun() async throws {
        let dir = try scratchDir()
        let identity = try FileIdentity.read(try sample("一.mov", bytes: 1000, in: dir).path)
        let asset = ImportAsset(id: "a0", identity: identity, media: eightSeconds).asset
        let work = dir.appendingPathComponent("作品"), transcripts = work.appendingPathComponent("transcripts")
        try FileManager.default.createDirectory(at: transcripts, withIntermediateDirectories: true)
        try Data("不是 JSON".utf8).write(to: transcripts.appendingPathComponent(identity.fingerprint + ".json"))
        let service = TranscriptionService(gate: gate, library: dir.path)
        service.attach(work)
        let states = await service.transcribe([asset], wait: .zero).map(said)
        #expect(states == ["failed:文字稿读不出来或存不下来，再试也一样；请用户看看磁盘是不是满了、作品文件夹能不能写"])
        #expect(!states.joined().contains("重新转写"))
    }

    /// 缺 offline.py 转不了：选文件夹时就要拦下，不存配置。
    @Test func aFolderWithoutTheOfflineGuardIsNotSaved() throws {
        let dir = try scratchDir()
        let root = dir.appendingPathComponent("环境")
        for path in ["venv/bin", "worker", "models"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        for path in ["venv/bin/python", "ffmpeg", "worker/run.py", "worker/worker.py"] {
            let file = root.appendingPathComponent(path)
            try Data().write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        }
        #expect { try TranscriptionSetup.save(folder: root, library: dir.path) } throws: { "\($0)".contains("worker/offline.py") }
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent(TranscriptionSetup.fileName).path))
    }

    /// 刚要读就换了作品：文档和文字稿都是新作品的，不会拿旧文档配新文字稿。
    @Test func thePageAndItsTranscriptsComeFromTheSameWork() async throws {
        let (tools, _, service, _, switchToB) = try await twoWorks()
        let a = await tools.endpoint.currentState().basis
        tools.media.transcripts = SwitchFirst(inner: service, then: switchToB)
        let page = try #require(await tools.call("read_transcript", arguments: [:], actor: "agent:测试"))
        let b = await tools.endpoint.currentState().basis
        #expect(a != b && page.structured?["basis"] == .string(b) && "\(page.content)".contains("乙"))
    }

    /// 脚本报的阶段进状态，也给助手面板看；转完就清掉。没报过就没有（上面各条的 running 都不带）。
    @Test func theStageIsPartOfTheRunningState() async throws {
        let stages = TranscriptionService.Stages(nil)
        let (service, worker, assets, _) = try rig(["一.mov"], stages: stages)
        _ = await service.transcribe(assets, wait: .zero)
        var starts = worker.startEvents()
        #expect(await starts.next() == "一.mov")
        #expect(stages.value == nil)
        worker.enter("一.mov", .preparing)
        #expect(said(await service.state(of: assets[0])) == "running:0.0:preparing" && stages.value == .preparing)
        worker.finish("一.mov", .success(try transcript("好")))
        #expect(await service.transcribe(assets, wait: .seconds(20)).map(said) == ["ready:好"])
        #expect(stages.value == nil)
    }

    /// 换了作品，取消的那条还没回收：面板上的阶段马上清掉，它晚报的阶段不认。
    @Test func aCancelledJobNoLongerReportsItsStage() async throws {
        let stages = TranscriptionService.Stages(nil)
        let (service, worker, assets, work) = try rig(["一.mov"], stages: stages)
        worker.ignoresCancel.insert("一.mov")
        _ = await service.transcribe(assets, wait: .zero)
        var starts = worker.startEvents()
        #expect(await starts.next() == "一.mov")
        worker.enter("一.mov", .checking)
        #expect(stages.value == .checking)
        service.attach(work.appendingPathComponent("另一个"))
        #expect(stages.value == nil)
        #expect(await service.transcribe(assets, wait: .zero).map(said) == ["queued"])
        worker.enter("一.mov", .recognizing)
        #expect(stages.value == nil)
    }

    /// 取消和转完撞在一起：旧作品的那条照样转完了，结果不算进新作品；它回收了才起新作品的下一条。
    @Test func aResultFromThePreviousWorkIsNotTaken() async throws {
        let (service, worker, assets, work) = try rig(["一.mov", "二.mov"])
        let (a, b) = (assets[0], assets[1])
        worker.ignoresCancel.insert("一.mov")
        _ = await service.transcribe([a], wait: .zero)
        var starts = worker.startEvents()
        #expect(await starts.next() == "一.mov")
        service.attach(work.appendingPathComponent("另一个"))
        #expect(await service.transcribe([b], wait: .zero).map(said) == ["queued"])  // 旧的那条还没回收
        worker.finish("一.mov", .success(try transcript("旧")))
        #expect(await starts.next() == "二.mov")
        #expect(said(await service.state(of: a)) == "none" && worker.peak == 1)
    }
}
