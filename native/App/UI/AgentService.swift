// 外接 Agent 的服务：主窗口排上后在作品库目录里开 MCP 套接字（小桥连它，不跟冷启动抢），退出时关。命令经
// 转发器（Core/AgentLink.swift）转给当前打开的作品；取画面、导出在这里接上媒体线，导入复用界面导入的路，
// 转写和应用内助手跟着打开的作品换。
import Agent
import Foundation
import Kernel
import Media

@MainActor
final class AgentService {
    let endpoint = WorkEndpoint()
    let transcripts: TranscriptionService
    let methods: MethodLibraryModel
    var askAssistant: PreferenceConsent.Ask = { _ in [:] }
    private(set) lazy var assistant: AssistantService = {
        let ask: PreferenceConsent.Ask = { [weak self] scopes in await self?.askAssistant(scopes) ?? [:] }
        return TestHooks().smokeAssistant(ask: ask) ?? AssistantService(
            preferences: AssistantPreferences(),
            keys: KeychainStore(bundleID: Bundle.main.bundleIdentifier ?? "com.editing-agent.native.dev"), ask: ask)
    }()
    private(set) lazy var assistantPane = AssistantPaneModel(assistant)
    private let exporter: Exporter
    private let media: MediaHooks
    /// 开的时候才建。
    private var server: MCPServer?
    private let stopped = StopFlag()

    init(mediaGate: FileGate, catalog: SourceCatalog, probe: @escaping MediaImport.Probe, library: String) {
        methods = MethodLibraryModel(MethodHash.library(directory: library, builtins: BuiltinMethods.spoken))
        let ep = endpoint
        exporter = Exporter(catalog: catalog)
        transcripts = TranscriptionService(gate: mediaGate, library: library)
        media = MediaHooks(frames: WorkFrames(grabber: FrameGrabber(catalog: catalog)),
                           importer: WorkImporter(endpoint: ep, gate: mediaGate, probe: probe),
                           exporter: WorkExporter(endpoint: ep, exporter: exporter),
                           transcripts: transcripts)
    }

    /// 换作品（nil 是回首页、退出）：命令和助手共享当前作品的草稿监听，取消旧助手和转写。
    func attach(_ target: WorkEndpoint.Target?) {
        let review = endpoint.attach(target)
        if let target {
            let exporter = WorkExporter(endpoint: endpoint, exporter: exporter, expectedEngine: target.engine)
            assistant.attach(target, media: MediaHooks(frames: media.frames, importer: media.importer,
                                                       exporter: exporter, transcripts: transcripts), review: review)
        } else {
            assistant.attach(nil)
        }
        transcripts.attach(target.map { URL(fileURLWithPath: $0.engine.path).deletingLastPathComponent() })
    }

    /// 套接字放在作品库目录里：`Library.defaultDirectory`（测试和计时改了作品库目录，套接字跟着走）。
    static func socketPath(libraryDirectory: String) -> String { libraryDirectory + "/agent.sock" }

    /// 主窗口排上之后调：在主线程下一圈开（首帧这时已经排好了，不跟冷启动抢）。不等显示链接、不靠定时，
    /// 屏幕锁着、睡着、窗口被挡住也照样开。计时的 inline 模式不开（那时不碰作品库目录）。
    func startAfterWindowOrdered(model: AppModel, onStarted: @escaping @MainActor () -> Void,
                                 onError: @escaping @MainActor (String) -> Void) {
        guard !model.isInline else { return }
        let path = Self.socketPath(libraryDirectory: model.directory), gate = model.libraryGate
        DispatchQueue.main.async {
            self.start(socketPath: path, gate: gate, onStarted: onStarted, onError: onError)
        }
    }

    /// 在作品库的门上开（目录可能在外接盘上，等系统授权时不挡界面）。开不了（比如已有一个应用在服务）
    /// 只影响外接 Agent，剪辑照常。只开一次；已经在退出了就不开。
    func start(socketPath: String, gate: FileGate, onStarted: @escaping @MainActor () -> Void = {},
               onError: @escaping @MainActor (String) -> Void) {
        guard server == nil, !stopped.isSet else { return }
        let server = MCPServer(tools: AgentTools(endpoint: endpoint, media: media, draftReview: endpoint.draftReview))
        self.server = server
        let stopped = self.stopped
        gate.run({
            guard !stopped.isSet else { return }
            try server.start(socketPath: socketPath)
            if stopped.isSet { server.stop() } // 开的同时主线程在退出：自己关掉，不留套接字
        }, completion: { result in
            MainActor.assumeIsolated {
                switch result {
                case .success: onStarted()
                case .failure(let e):
                    FileHandle.standardError.write(Data("剪辑Agent：Agent 服务没开起来：\(e)\n".utf8))
                    onError("\(e)")
                }
            }
        })
    }

    /// 退出时：关掉所有连接（小桥随之退出），删掉套接字文件。正在执行的命令照常做完、落盘。还没开的不再开。
    func stop() {
        assistant.attach(nil)
        endpoint.attach(nil)
        stopped.set()
        server?.stop()
    }
}

/// 「已经在退出」：主线程设，作品库的门上读。
private final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

/// read_frame：工具层给的那份文档（默认是 Agent 的草稿，也可能是工程）某处合成后的一帧。
struct WorkFrames: FrameProvider {
    let grabber: FrameGrabber

    func frame(_ document: Document, at time: Ticks, maxDimension: Int) async throws -> FrameImage {
        let s = try await grabber.frame(document, at: time, maxDimension: maxDimension)
        return FrameImage(data: s.data, mimeType: s.mimeType, width: s.width, height: s.height)
    }
}

/// export_video：不改工程，写完才返回。结果里 duration 是成片时长，elapsed 是导出用时（都是秒）。
struct WorkExporter: ExportProvider {
    struct Refused: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    let endpoint: WorkEndpoint
    let exporter: Exporter
    /// 应用内助手只导会话绑定的工程；外接 Agent 每次按打开的作品转发。
    var expectedEngine: Engine? = nil

    func export(_ request: ExportRequest, actor: String) async throws -> ExportResult {
        let target = try endpoint.current()
        if let expectedEngine, target.engine !== expectedEngine { throw AssistantSessionError.cancelled }
        try Task.checkCancellation()
        guard let options = ExportOptions.preset(request.preset) else {
            throw Refused(message: "没有预设「\(request.preset ?? "")」，可选：\(ExportOptions.presetNames.joined(separator: "、"))")
        }
        let url: URL
        if let p = request.path {
            guard p.hasPrefix("/") else { throw Refused(message: "path 要是绝对路径") }
            url = URL(fileURLWithPath: p)
        } else {
            url = try Self.defaultURL(name: target.name)
        }
        let started = ContinuousClock.now
        let summary = try await exporter.export(await target.engine.exportDocument(), to: url, options: options)
        let took = ContinuousClock.now - started
        return ExportResult(path: url.path, duration: Double(summary.duration) / Double(TimeBase.perSecond),
                            elapsed: Double(took.components.seconds) + Double(took.components.attoseconds) / 1e18,
                            bytes: summary.bytes)
    }

    /// 默认位置：`~/Movies/剪辑Agent/<作品名>-<时间>.mp4`（系统盘，检查点一定的）。界面的存储面板也从这里起。
    static func defaultURL(name: String, now: Date = Date()) throws -> URL {
        let dir = try defaultFolder()
        return dir.appendingPathComponent(UIText.exportFileName(name, at: now))
    }

    /// `~/Movies/剪辑Agent`，没有就建。
    static func defaultFolder() throws -> URL {
        let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory() + "/Movies")
        let dir = movies.appendingPathComponent(UIText.exportFolder, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}
