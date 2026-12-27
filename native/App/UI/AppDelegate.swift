// 应用：菜单、一个主窗口（首页和编辑器在同一个窗口里切换，10 第 2 节）、新建、打开、改名、移到最近删除。
// 关窗不退出：应用驻留，点程序坞图标（系统发「重新打开」事件）把窗口叫回来（检查点一，V1 叫回 42 毫秒）。
// 退出时先停 Agent 服务，从编辑页直接退出的存一张封面帧，再等打开着的作品关完（内核的 close）；命令早在执行时
// 就落盘了，这一步只是收尾。外接 Agent 的服务在主窗口排上后才开，命令经转发器转给当前打开的作品（见
// AgentService）；打开、回首页时换目标。菜单在 MainMenu.swift，测试钩子在 TestHooks.swift。
import AppKit
import Kernel
import Media
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuItemValidation {
    private let model: AppModel
    private let agent: AgentService
    private let catalog: SourceCatalog
    private let probe = LaunchProbe.shared
    private let hooks = TestHooks()
    private let fcpxml = FCPXMLExportPanel()
    /// SIGTERM（冒烟脚本、关机）按正常退出走：停服务、关作品。测试模式下还有 SIGUSR1：回首页；SIGUSR2：
    /// 在时间线上模拟剪一刀、拖一段（TestHooks.driveTimeline）。
    private var signals: [DispatchSourceSignal] = []
    private var window: NSWindow!
    private var settingsWindow: NSWindow?
    private var methodsWindow: NSWindow?
    private var home: HomeViewController!
    private var editor: EditorViewController?
    /// 正在打开的作品（打开要等作品库的门，期间再点不重复开）。
    private var opening: String?
    /// 冷启动接着上次（只认一次）。
    private var resume = Resume()

    init(model: AppModel, agent: AgentService, catalog: SourceCatalog) {
        self.model = model
        self.agent = agent
        self.catalog = catalog
        super.init()
        agent.askAssistant = { [weak self] scopes in
            guard let self, let window else { return [:] }
            return await AssistantConsent.ask(scopes, in: window, stop: agent.assistantPane.stop)
        }
    }

    // MARK: 启动

    func applicationWillFinishLaunching(_ notification: Notification) {
        probe.mark("will_finish_launching")
        NSWindow.allowsAutomaticWindowTabbing = false
        NSApp.appearance = NSAppearance(named: .darkAqua)
        probe.mark("appearance_set")
        NSApp.mainMenu = MainMenu.build(target: self)
        probe.mark("menu_built")
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        probe.mark("did_finish_launching")
        home = HomeViewController(model: model, onOpen: { [weak self] in self?.open($0) },
                                  onNew: { [weak self] in self?.newWork(nil) })
        home.onRename = { [weak self] in self?.rename($0) }
        home.onDelete = { [weak self] in self?.moveToRecentlyDeleted($0) }
        home.onImportLegacy = { [weak self] in self?.importLegacy() }
        model.onListChange = { [weak self] in
            self?.home.render()
            self?.openRequestedWork()
        }
        model.onCoverChange = { [weak self] in self?.home.coverChanged($0) }
        window = buildWindow()
        probe.mark("window_built")
        show(home)
        probe.mark("home_loaded")
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        probe.windowOrdered(window) { [weak self] in self?.home.probeClickPoint() }
        hooks.windowOrdered(window)
        agent.startAfterWindowOrdered(model: model, onStarted: { [hooks] in hooks.agentListening() },
                                      onError: { [weak self] in
            self?.hooks.startupFailure("启动 Agent 服务：\($0)")
            self?.home.showError(UIText.agentUnavailable($0))
        })
        signals.append(watchSignal(SIGTERM) { [weak self] in
            // 测试模式：先让预览开始重组再退出（重组还在飞），冒烟核对封面照样写出来、应用照常退出
            if let self, self.hooks.enabled { self.editor?.reloadPreview() }
            NSApp.terminate(nil)
        })
        if hooks.enabled {
            signals.append(watchSignal(SIGUSR1) { [weak self] in
                guard let self else { return }
                self.editor?.reloadPreview() // 回首页也是预览重组还在飞的时候
                self.closeWork(nil)
                self.hooks.homeShown(self.window, self.home)
            })
            signals.append(watchSignal(SIGUSR2) { [weak self] in self?.hooks.driveTimeline(self?.editor) })
            home.onCoverShown = { [hooks] in hooks.coverShownOnHome($0) }
        }
        openRequestedWork() // 作品列表可能在窗口建好之前就读出来了
        if probe.opensFirstWork {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                if let w = self?.model.works.first { self?.open(w) }
            }
        }
    }

    private func buildWindow() -> NSWindow {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                         backing: .buffered, defer: false)
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.title = UIText.appName
        w.isReleasedWhenClosed = false
        w.isRestorable = false
        w.minSize = NSSize(width: 960, height: 600)
        w.backgroundColor = Theme.background
        w.delegate = self
        w.center()
        if !probe.enabled, !hooks.enabled { w.setFrameAutosaveName("主窗口") }
        return w
    }

    /// 换窗口里的页面，保持窗口大小（直接换 contentViewController 会把窗口缩放成页面的初始大小）。
    private func show(_ page: NSViewController) {
        if let bounds = window.contentView?.bounds { page.view.frame = bounds }
        window.contentViewController = page
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        if notification.object as? NSWindow === window, window.occlusionState.contains(.visible) {
            probe.windowVisible()
            hooks.windowVisible()
        }
    }

    // MARK: 驻留

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        agent.stop()
        var pending: [Task<Void, Never>] = []
        if let export = fcpxml.cancelBeforeQuit() { pending.append(export) }
        if let e = editor {
            agent.attach(nil)
            model.saveCover(e.work.id, jpeg: e.coverFrame())
            if let export = e.exportControl.cancelBeforeQuit() { pending.append(export) } // 导到一半的收拾干净再退
            e.tearDown()
            model.close(e.work.id, e.queue)
        }
        pending += model.pendingCloses
        if let legacy = model.stopLegacyImportBeforeQuit() { pending.append(legacy) } // 停在两个作品之间
        pending += model.pendingCoverSaves // 回首页时开始存、还没写完的也等
        guard !pending.isEmpty else { return .terminateNow }
        Task.detached {
            for t in pending { await t.value }
            // 回话不走主队列：terminate 常是从主队列的回调里调的，那时 AppKit 在里面转等回话的循环，
            // 主队列排不上，等于自己等自己。直接往主线程的 run loop 塞一块（common 含等回话的模式）。
            CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
                MainActor.assumeIsolated { NSApp.reply(toApplicationShouldTerminate: true) }
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
        return .terminateLater
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !window.isVisible else { return false }
        let t = probe.reopenEvent()
        showWindow(nil)
        probe.reopened(window, eventWall: t)
        return false
    }

    @objc func showWindow(_ sender: Any?) {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    @objc func showSettings(_ sender: Any?) {
        if settingsWindow == nil {
            let page = AssistantSettingsPage(model: AssistantSettingsModel(agent.assistant), preferences: agent.assistant.preferences,
                                             library: model.directory, gate: model.libraryGate)
            let settings = NSWindow(contentViewController: NSHostingController(rootView: page))
            settings.title = "设置 · 助手"
            settings.isReleasedWhenClosed = false
            settings.delegate = self
            settings.center()
            settingsWindow = settings
        }
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    @objc func showMethods(_ sender: Any?) {
        if methodsWindow == nil {
            let page = MethodLibraryPage(model: agent.methods)
            let window = NSWindow(contentViewController: NSHostingController(rootView: page))
            window.title = "方法库"
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            methodsWindow = window
        }
        if let methodsWindow {
            methodsWindow.makeKeyAndOrderFront(nil)
            hooks.methodLibraryShown(methodsWindow)
        }
    }

    func windowWillClose(_ notification: Notification) {
        if notification.object as? NSWindow === methodsWindow { methodsWindow = nil }
        if notification.object as? NSWindow === settingsWindow { settingsWindow = nil }
    }

    // MARK: 作品

    @objc func newWork(_ sender: Any?) {
        showWindow(nil)
        if case .loaded = model.listState {} else { return }
        let alert = NSAlert()
        alert.messageText = UIText.newWorkTitle
        alert.informativeText = UIText.newWorkMessage
        let field = NSTextField(string: model.defaultName())
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        field.placeholderString = model.defaultName()
        alert.accessoryView = field
        alert.addButton(withTitle: UIText.create)
        alert.addButton(withTitle: UIText.cancel)
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            self.model.create(name: field.stringValue) { result in
                switch result {
                case .success(let w): self.open(w)
                case .failure(let e): self.showError(UIText.createFailed("\(e)"))
                }
            }
        }
    }

    /// 打开作品：在作品库的门上拿到它的 Engine，再进编辑器。
    func open(_ work: WorkRow) {
        guard opening == nil, editor == nil, model.legacyRun == nil else { return } // 导入旧作品时不开作品
        opening = work.id
        model.open(work.id, onSlow: { [weak self] in
            self?.home.showWaitingDisk()
        }, completion: { [weak self] result in
            guard let self else { return }
            self.opening = nil
            self.home.dismissBanner()
            switch result {
            case .success(let engine):
                self.attachAgent(work, engine)
                let e = EditorViewController(work: work, engine: engine, model: self.model, catalog: self.catalog,
                                             assistantPane: AssistantPane(model: self.agent.assistantPane, methods: self.agent.methods,
                                                 showMethods: { [weak self] in self?.showMethods(nil) }), onBack: { [weak self] in self?.closeWork(nil) })
                if self.hooks.enabled { e.onPreviewShown = { [hooks = self.hooks] in hooks.previewShown($0) } }
                self.editor = e
                self.show(e)
                self.probe.note("reopened_work", work.id)
                self.probe.mark("reopened")
                self.window.title = work.name
                self.showWindow(nil)
                self.model.rememberWork(work.id)
                if !self.hooks.adoptsAutomatically(work.id) {
                    self.hooks.editorWired(work.id, editor: e, agent: self.agent)
                }
            case .failure(let err):
                self.hooks.startupFailure("打开作品 \(work.id)：\(err)")
                self.home.showError(UIText.openFailed("\(err)"))
                self.model.rememberWork(nil) // 免得下次启动又失败
            }
        })
    }

    /// 导入旧作品：旧版开着就提示先退出；没开就弹表单跑导入，停下就取消（内核停在两个作品之间）。正在打开、
    /// 已经开着作品时不导（和 `open` 互斥）：导入续跑会把没动过的半截作品换掉，编辑页不能挂在被换掉的那份上。
    private func importLegacy() {
        guard opening == nil, editor == nil, model.legacyRun == nil else { return }
        if let hint = LegacyApp.hintNow() { return showError(hint) }
        let sheet = LegacyImportSheet()
        sheet.onStop = { [weak self] in self?.model.legacyRun?.cancel() }
        home.presentAsSheet(sheet)
        model.importLegacy(onStep: { [weak sheet] in sheet?.step($0) }, completion: { [weak sheet] in sheet?.finish($0) })
    }

    @objc func closeWork(_ sender: Any?) {
        guard let e = editor else { return }
        hooks.editorClosing(e.work.id)
        editor = nil
        model.rememberWork(nil) // 主动回首页；⌘Q、关窗不经这里
        agent.attach(nil)
        model.saveCover(e.work.id, jpeg: e.coverFrame())
        e.tearDown()
        model.close(e.work.id, e.queue)
        let catalog = self.catalog
        Task { await catalog.removeAll() }
        show(home)
        window.title = UIText.appName
        home.select(e.work.id)
        model.loadList()
    }

    @objc func importMedia(_ sender: Any?) { editor?.importMedia(sender) }
    @objc func showStyleCards(_ sender: Any?) { editor?.showStyleCards() }
    @objc func exportFCPXML(_ sender: Any?) {
        guard let editor else { return }
        fcpxml.choose(engine: editor.engine, title: editor.exportControl.workName, window: window,
                      preselected: hooks.fcpxmlDestination(named:))
    }

    /// 菜单栏「改名…」：编辑器里改当前作品，首页改选中的作品。
    @objc func renameWork(_ sender: Any?) {
        if let e = editor {
            rename(model.works.first { $0.id == e.work.id } ?? e.work)
        } else if let w = home.selectedWork {
            rename(w)
        }
    }

    /// 菜单栏「移到最近删除」：只在首页，对选中的作品。
    @objc func deleteWork(_ sender: Any?) {
        if editor == nil, let w = home.selectedWork { moveToRecentlyDeleted(w) }
    }

    private func rename(_ w: WorkRow) {
        let alert = NSAlert()
        alert.messageText = UIText.renameTitle
        let field = NSTextField(string: w.name)
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: UIText.rename)
        alert.addButton(withTitle: UIText.cancel)
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            self.model.rename(w.id, to: field.stringValue) { result in
                switch result {
                case .success(let name):
                    self.agent.endpoint.rename(w.id, to: name)
                    if let e = self.editor, e.work.id == w.id {
                        e.renamed(name)
                        self.window.title = name
                    }
                case .failure(let err): self.showError(UIText.renameFailed("\(err)"))
                }
            }
        }
    }

    // MARK: Agent 服务

    /// 转发器换到刚打开的作品。测试要开自动采用的先开（记一条 user 的日志）再接上，Agent 的第一条命令
    /// 一定在它之后。
    private func attachAgent(_ work: WorkRow, _ engine: Engine) {
        let target = WorkEndpoint.Target(id: work.id, name: work.name, engine: engine)
        guard hooks.adoptsAutomatically(work.id) else {
            agent.attach(target)
            return
        }
        Task { @MainActor in
            await self.hooks.turnOnAutoAdopt(engine)
            if self.editor?.engine === engine { self.agent.attach(target) }
            self.hooks.editorWired(work.id, editor: self.editor, agent: self.agent)
        }
    }

    /// 测试用（`EDITING_AGENT_OPEN_WORK`）：作品列表读出来后打开那个作品。
    private func openRequestedWork() {
        hooks.openRequestedWork(model, open: { [weak self] in self?.open($0) },
                                failed: { [weak self] in self?.showError($0) })
        resumeLastWork()
    }

    /// 冷启动第一次读到作品列表时回到上次的作品。测试钩子按它们自己的来；计时工具用隔离作品库，里面没有记录。
    private func resumeLastWork() {
        guard !hooks.enabled, case .loaded = model.listState else { return }
        let busy = opening != nil || editor != nil || model.legacyRun != nil
        switch resume.step(last: model.lastWork, works: model.works, busy: busy) {
        case .open(let w): open(w)
        case .forget: model.rememberWork(nil)
        case .stay: break
        }
    }

    private func moveToRecentlyDeleted(_ w: WorkRow) {
        guard editor == nil, opening != w.id else { return }
        model.moveToRecentlyDeleted(w.id) { [weak self] result in
            switch result {
            case .success: self?.home.showDeleted(w)
            case .failure(let err): self?.home.showError(UIText.deleteFailed("\(err)"))
            }
        }
    }

    private func showError(_ message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = message
        alert.addButton(withTitle: UIText.close)
        alert.beginSheetModal(for: window)
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(closeWork(_:)): return editor != nil
        case #selector(importMedia(_:)): return editor?.canImport == true
        case #selector(showStyleCards(_:)): return editor != nil
        case #selector(exportFCPXML(_:)): return editor != nil && !fcpxml.isBusy
        case #selector(renameWork(_:)): return editor != nil || home?.selectedWork != nil
        case #selector(deleteWork(_:)): return editor == nil && home?.selectedWork != nil
        case #selector(newWork(_:)):
            if case .loaded = model.listState { return true }
            return false
        default: return true
        }
    }
}
