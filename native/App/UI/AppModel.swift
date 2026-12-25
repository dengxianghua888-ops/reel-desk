// 界面和内核之间的一层。作品库是内核的 `Library`，它的活排到作品库的门上；碰素材文件的活排到素材的门上；
// 结果回到主线程。打开着的作品的 `Engine` 也在这里管：同一个作品同一时间只开一个，关了的要等关完才能再开。
import AppKit
import Kernel

@MainActor
final class AppModel {
    enum ListState: Equatable {
        case loading
        /// 超过 1 秒还没读出来：多半是在等系统的磁盘访问授权。
        case waiting
        case loaded([WorkRow])
        case failed(String)
    }

    let libraryGate = FileGate(label: "library")
    let mediaGate = FileGate(label: "media")
    private(set) var listState: ListState = .loading
    /// 上次在编辑的作品 id，和作品列表一起读出来（见 LastWork）。
    private(set) var lastWork: String?
    /// 作品列表状态变了（读出来、等太久、出错、新建改名删除了作品）。
    var onListChange: (() -> Void)?
    /// 媒体探测（媒体线提供）。没接上之前为 nil，界面上导入不可用。
    var probe: MediaImport.Probe?
    private let handle: LibraryHandle
    /// 计时模式递进来的作品列表（见 LaunchProbe），不读盘、不写盘。
    private let inline: [WorkRow]?
    /// 正在关的作品。
    private var closing: [String: Task<Void, Never>] = [:]
    /// 正在跑的旧作品导入（LegacyEntry.swift）；跑完为 nil。
    var legacyRun: Task<Result<LegacyReport, Error>, Never>?
    /// 正在存的封面（写成了回新的作品列表）。
    private let coverSaves = CoverSaves<[WorkRow]>()

    init(directory: String, inlineWorks: [WorkRow]? = nil) {
        handle = LibraryHandle(directory: directory)
        inline = inlineWorks
    }

    /// 作品库目录：`EDITING_AGENT_LIBRARY_DIR`（测试、计时用临时目录），否则内核定的应用支持目录。
    static func libraryDirectory() -> String {
        let env = ProcessInfo.processInfo.environment["EDITING_AGENT_LIBRARY_DIR"] ?? ""
        return env.isEmpty ? Library.defaultDirectory : env
    }

    // MARK: 作品列表

    /// 读作品列表。启动时在 main 里就调，和窗口初始化并行。
    func loadList() {
        if let inline {
            set(.loaded(inline))
            return
        }
        if case .loaded = listState {} else { set(.loading) }
        let handle = self.handle
        libraryGate.run({ () throws -> ([WorkRow], String?) in
            (try handle.library().list().map(WorkRow.init), LastWork(library: handle.directory).read())
        }, onSlow: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.listState == .loading else { return }
                self.set(.waiting)
            }
        }, completion: { [weak self] result in
            MainActor.assumeIsolated {
                switch result {
                case .success(let (works, last)):
                    self?.lastWork = last
                    self?.set(.loaded(works))
                case .failure(let e): self?.set(.failed("\(e)"))
                }
            }
        })
    }

    /// 记住上次在编辑的作品（nil 是清掉）；写不成只记日志。
    func rememberWork(_ id: String?) {
        guard inline == nil else { return }
        let record = LastWork(library: handle.directory)
        libraryGate.run({ try record.write(id) }, completion: { result in
            if case .failure(let e) = result {
                FileHandle.standardError.write(Data("剪辑Agent：没记下上次的作品：\(e)\n".utf8))
            }
        })
    }

    var works: [WorkRow] {
        if case .loaded(let w) = listState { return w }
        return []
    }

    func defaultName() -> String { WorkNames.defaultName(existing: works.map(\.name)) }

    func create(name: String, completion: @escaping @MainActor (Result<WorkRow, Error>) -> Void) {
        let clean = WorkNames.clean(name, fallback: defaultName())
        change({ WorkRow(try $0.create(name: clean)) }, completion: completion)
    }

    func rename(_ id: String, to name: String, completion: @escaping @MainActor (Result<String, Error>) -> Void) {
        let old = works.first { $0.id == id }?.name ?? ""
        let clean = WorkNames.clean(name, fallback: old)
        change({ try $0.rename(id, to: clean); return clean }, completion: completion)
    }

    /// 移到最近删除：内核只做标记，作品文件一个不动（红线：不删用户数据），`restore` 能找回。
    func moveToRecentlyDeleted(_ id: String, completion: @escaping @MainActor (Result<Void, Error>) -> Void) {
        change({ try $0.delete(id) }, completion: completion)
    }

    func restore(_ id: String, completion: @escaping @MainActor (Result<Void, Error>) -> Void) {
        change({ try $0.restore(id) }, completion: completion)
    }

    /// 在作品库的门上改一次，再读一遍列表。
    private func change<T: Sendable>(_ body: @escaping @Sendable (Library) throws -> T,
                                     completion: @escaping @MainActor (Result<T, Error>) -> Void) {
        guard inline == nil else {
            completion(.failure(KernelError.invalid("计时模式不写作品库")))
            return
        }
        let handle = self.handle
        libraryGate.run({ () throws -> (T, [WorkRow]) in
            let lib = try handle.library()
            let value = try body(lib)
            return (value, try lib.list().map(WorkRow.init))
        }, completion: { [weak self] result in
            MainActor.assumeIsolated {
                if case .success(let (_, all)) = result { self?.set(.loaded(all)) }
                completion(result.map { $0.0 })
            }
        })
    }

    // MARK: 打开和关闭作品

    /// 打开作品，拿到它的 `Engine`（以后 Agent 也用这一个）。同一个作品还没关完就等它关完。
    func open(_ id: String, onSlow: @escaping @MainActor () -> Void,
              completion: @escaping @MainActor (Result<Engine, Error>) -> Void) {
        let previous = closing[id]
        let handle = self.handle
        Task { @MainActor in
            await previous?.value
            self.libraryGate.run({ try handle.library().open(id) }, onSlow: {
                MainActor.assumeIsolated { onSlow() }
            }, completion: { result in
                MainActor.assumeIsolated { completion(result) }
            })
        }
    }

    /// 关作品：先等编辑页排着的命令做完（已经做出来的手势一条不丢），再等后台快照写完、关库（内核的
    /// `close`），不挡界面。每条命令在 `perform` 返回时已落盘，不靠关库这一步。
    func close(_ id: String, _ queue: EditQueue) {
        let task = Task.detached { await queue.closeEngine() } // 不继承主线程：退出时主队列可能排不上
        closing[id] = task
        Task { @MainActor [weak self] in
            await task.value
            if self?.closing[id] == task { self?.closing[id] = nil }
        }
    }

    /// 回首页、退出时存封面帧：图片写进作品目录（`cover.jpg`，整份写好再换上），再记进作品库。封面只是
    /// 打开前先贴的一张图，不是工程内容；写不成不影响作品。
    /// - `jpeg` 是正在取的那一帧（EditorViewController.coverFrame），取到了才存；没取到（超时、取不出）旧封面留着。
    /// - 同一个作品按请求的先后写：回首页又打开又回首页，前一次的帧晚取到也盖不掉后一次的。
    /// - 取帧、写都不经主队列（退出时主队列可能排不上），结果在门上交回（`FileGate.value`）；退出前等
    ///   `pendingCoverSaves`。写成了再到主线程上换作品列表、报 `onCoverChange`。
    func saveCover(_ id: String, jpeg: Task<Data?, Never>) {
        guard inline == nil else { return }
        let handle = self.handle, gate = libraryGate
        let task = coverSaves.enqueue(id, jpeg: jpeg) { data in
            (try? await gate.value { () throws -> [WorkRow]? in
                let lib = try handle.library()
                return try CoverFrame.write(data, id: id, in: lib) ? lib.list().map(WorkRow.init) : nil
            }.get()) ?? nil
        }
        Task { @MainActor [weak self] in
            guard let rows = await task.value, let self else { return }
            self.set(.loaded(rows))
            self.onCoverChange?(id)
        }
    }

    /// 还在取、在写的封面（退出前等它们写完；取帧各自最多等 5 秒）。
    var pendingCoverSaves: [Task<Void, Never>] { coverSaves.pending }

    /// 某个作品的封面换了（首页丢掉缓存的缩略图）。
    var onCoverChange: ((String) -> Void)?

    /// 读一张封面（在作品库的门上，作品库可能在外接盘上）。
    func loadCover(_ path: String, completion: @escaping @MainActor (Data?) -> Void) {
        libraryGate.run({ try? Data(contentsOf: URL(fileURLWithPath: path)) }, completion: { result in
            MainActor.assumeIsolated { completion((try? result.get()) ?? nil) }
        })
    }

    /// 计时模式：作品列表是递进来的，不读写作品库、不开 Agent 服务。
    var isInline: Bool { inline != nil }

    /// 作品库目录（Agent 套接字放这里）。
    var directory: String { handle.directory }

    /// 还在关的作品（退出前等它们关完）。
    var pendingCloses: [Task<Void, Never>] { Array(closing.values) }

    // MARK: 素材

    /// 作品的素材清单（从文档读），再逐个核对原文件（在素材的门上，可能等外接盘的授权）。按文件名排。
    func media(of engine: Engine, onSlow: @escaping @MainActor () -> Void,
               completion: @escaping @MainActor (Result<[(Asset, AssetStatus)], Error>) -> Void) {
        Task { @MainActor in
            // 只拷出素材，文档副本这一句用完就放（一直拿着会让下一条命令写时复制，不变量第 1 条）
            let assets = Array(await engine.document().assets.values)
            self.mediaGate.run({ MediaFiles.statuses(assets) }, onSlow: {
                MainActor.assumeIsolated { onSlow() }
            }, completion: { result in
                MainActor.assumeIsolated { completion(result) }
            })
        }
    }

    /// 导入用户在打开面板里选中的文件（见 `MediaImport.run`）。
    func importMedia(_ urls: [URL], into engine: Engine, onSlow: @escaping @MainActor () -> Void,
                     completion: @escaping @MainActor (MediaImport.Outcome) -> Void) {
        guard let probe else { return }
        let gate = mediaGate
        Task { @MainActor in
            let out = await MediaImport.run(urls, into: engine, gate: gate, probe: probe, onSlow: {
                MainActor.assumeIsolated { onSlow() }
            })
            completion(out)
        }
    }

    private func set(_ s: ListState) {
        listState = s
        let name: String
        switch s {
        case .loading: name = "loading"
        case .waiting: name = "waiting"
        case .loaded: name = "loaded"
        case .failed: name = "failed"
        }
        LaunchProbe.shared.mark("library_\(name)")
        LaunchProbe.shared.note("library_state", name)
        onListChange?()
    }
}

// MARK: 导入旧作品

extension AppModel {
    /// 旧版有没有数据（入口出不出现）：在作品库的门上看一次旧库的文件在不在（内核判断）。
    func hasLegacyData(_ completion: @escaping @MainActor (Bool) -> Void) {
        guard inline == nil else { return completion(false) }
        let old = LegacyApp.dataDirectory(library: handle.directory)
        libraryGate.run({ LegacyCopy.isLegacyDirectory(old) }, completion: { result in
            MainActor.assumeIsolated { completion((try? result.get()) ?? false) }
        })
    }

    /// 导入旧作品：等正在关的作品关完，跑内核的导入（探测用媒体线的 MediaProbe，就是导入素材用的那个），不经
    /// 主线程跑。内核每报一次进度，按顺序在主线程上交给 `onStep`（导完一个就出它那一段）；跑完出总的结果，重读
    /// 作品列表。停下（取消）时内核停在两个作品之间，回来的是 CancellationError。
    func importLegacy(onStep: @escaping @MainActor @Sendable (LegacyStep) -> Void,
                      completion: @escaping @MainActor (Result<LegacyReport, Error>) -> Void) {
        guard inline == nil, legacyRun == nil, let probe else {
            return completion(.failure(KernelError.invalid(UIText.legacyUnavailable)))
        }
        let handle = self.handle, gate = libraryGate, closes = pendingCloses
        let old = LegacyApp.dataDirectory(library: handle.directory)
        let run = Task.detached { () -> Result<LegacyReport, Error> in
            for t in closes { await t.value }
            do {
                let lib = try await gate.value { try handle.library() }.get()
                let names: @Sendable () -> [String: String] = {
                    Dictionary(((try? lib.list()) ?? []).map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
                }
                let outcomes = try await LegacyImport.run(from: old, into: lib,
                                                         probe: { try await probe(URL(fileURLWithPath: $0)) },
                                                         progress: { p in
                    let step = LegacyApp.step(p, names: names)
                    // 主队列先进先出：进度按内核报的顺序上屏，也都排在跑完的结果前面
                    DispatchQueue.main.async { MainActor.assumeIsolated { onStep(step) } }
                })
                return .success(LegacyApp.report(outcomes, names: names()))
            } catch {
                return .failure(error)
            }
        }
        legacyRun = run
        Task { @MainActor [weak self] in
            let result = await run.value
            self?.legacyRun = nil
            self?.loadList()
            completion(result)
        }
    }

    /// 退出前：停下导入、等它收尾（不经主线程，退出时主队列可能排不上）。
    func stopLegacyImportBeforeQuit() -> Task<Void, Never>? {
        guard let run = legacyRun else { return nil }
        run.cancel()
        return Task.detached { _ = await run.value }
    }
}

/// 作品库句柄：第一次用时打开（建目录、建表）。只在作品库的门上用，门是串行队列，不用另加锁。
private final class LibraryHandle: @unchecked Sendable {
    let directory: String
    private var opened: Library?

    init(directory: String) { self.directory = directory }

    func library() throws -> Library {
        if let opened { return opened }
        let lib = try Library.open(directory)
        opened = lib
        return lib
    }
}
