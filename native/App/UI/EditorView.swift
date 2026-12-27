// 编辑器：顶栏（返回、作品名、保存状态、撤销重做、记录、导出），左栏「素材」，预览、属性栏和时间线。
// 素材栏的读取和导入、保存状态、导出的结果在 EditorMedia.swift。
// 作品打开着就有它的 `Engine`；改作品只走命令（不变量第 4 条），执行者都是 user：导入走 `ImportAsset`，
// 时间线发来的意图（剪、拖、裁、删、加文字）换成对应的命令，一个接一个交给引擎，一个手势一步撤销。导入只碰
// 用户在系统打开面板里选中的文件。预览先贴封面帧，再换成合成的画面；文档变了（界面的命令、撤销重做、外接
// Agent 的提交）重组预览、重切时间线。记录面板只读当前作品的已提交命令。
import Agent
import AppKit
import Kernel
import Media
import SwiftUI

@MainActor
final class EditorViewController: NSViewController {
    let work: WorkRow
    let engine: Engine
    let model: AppModel
    private let onBack: @MainActor () -> Void
    let banner = Banner()
    let saveState = Theme.label(UIText.saved, size: 12, color: Theme.muted)
    private let nameLabel: NSTextField
    let mediaPanel: MediaPanel
    private let preview: PreviewPane
    /// 取封面帧（和预览共用打开过的素材）。
    private let grabber: FrameGrabber
    let timeline: TimelinePane
    let properties = PropertiesPanel()
    let assistantPane: AssistantPane
    let comparisons: ThreeVersions
    let comparisonPane: ThreeVersionsPane
    private var comparisonHeight: NSLayoutConstraint!
    private var assistantView: NSView?
    private weak var assistantButton: NSButton?
    private var restoreAssistant = false
    private let journal: JournalPage
    private var journalView: NSView?
    /// 顶栏的导出（按钮、进度、取消）。
    let exportControl: ExportControl
    private var undoButton: NSButton!
    private var redoButton: NSButton!
    private var canUndo = false
    private var canRedo = false
    /// 排着的命令：一条做完再做下一条，日志里的顺序就是手势的顺序。关作品、退出前先等它做完再关引擎。
    let queue: EditQueue
    /// 排进去、界面还没收到结果的条数；`settled` 等它归零。
    private var outstanding = 0
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    /// 跟着工程刷新（订阅内核的变更流）、跟着草稿刷新审阅条（草稿事件流）；离开编辑页时都取消。
    private var follow: Task<Void, Never>?
    private var drafts: Task<Void, Never>?
    /// 素材栏该显示的素材表：提交后它变了（加了、删了、换了文件）才重读；核对完已经过时的清单不上屏。
    var listing = AssetListing()
    /// 还没写完的导入、命令有几个（「正在保存…」跟着它）。
    var writes: Int { queue.saves.writes }

    init(work: WorkRow, engine: Engine, model: AppModel, catalog: SourceCatalog,
         assistantPane: AssistantPane, onBack: @escaping @MainActor () -> Void) {
        self.work = work
        self.engine = engine
        journal = JournalPage(engine: engine)
        self.model = model
        self.assistantPane = assistantPane
        comparisons = ThreeVersions(engine: engine, work: work.id)
        comparisonPane = ThreeVersionsPane(comparisons)
        nameLabel = Theme.label(work.name, size: 14, weight: .medium)
        self.onBack = onBack
        mediaPanel = MediaPanel()
        preview = PreviewPane(catalog: catalog)
        grabber = FrameGrabber(catalog: catalog)
        timeline = TimelinePane(engine: engine)
        exportControl = ExportControl(engine: engine, catalog: catalog, workName: work.name)
        queue = EditQueue(engine: engine)
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("不用 nib") }

    override func loadView() {
        let root = Theme.fill(Theme.background)
        root.frame = NSRect(x: 0, y: 0, width: 1280, height: 800)
        let bar = buildTopBar()
        root.pin(bar, bottom: nil)
        let line = Theme.separator()
        root.addSubview(line)
        root.addSubview(banner)
        root.addSubview(comparisonPane)
        comparisonHeight = comparisonPane.heightAnchor.constraint(equalToConstant: 0)
        comparisonPane.isHidden = true

        mediaPanel.onImport = { [weak self] in self?.importMedia(nil) }
        mediaPanel.onAppend = { [weak self] in self?.timeline.send(.append(asset: $0.id, length: $0.media.duration)) }
        mediaPanel.onOverlay = { [weak self] in self?.overlay($0) }
        mediaPanel.setImportEnabled(model.probe != nil)
        let mediaLine = Theme.separator()
        let propertiesLine = Theme.separator()
        let timelineLine = Theme.separator()
        for v in [mediaPanel, mediaLine, preview, propertiesLine, properties, timelineLine, timeline] { root.addSubview(v) }
        wireTimeline()

        NSLayoutConstraint.activate([
            bar.heightAnchor.constraint(equalToConstant: Theme.topBarHeight),
            line.topAnchor.constraint(equalTo: bar.bottomAnchor),
            line.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            line.heightAnchor.constraint(equalToConstant: 1),
            banner.topAnchor.constraint(equalTo: line.bottomAnchor),
            banner.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            banner.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            comparisonPane.topAnchor.constraint(equalTo: banner.bottomAnchor),
            comparisonPane.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            comparisonPane.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            comparisonHeight,
            mediaPanel.topAnchor.constraint(equalTo: comparisonPane.bottomAnchor),
            mediaPanel.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            mediaPanel.widthAnchor.constraint(equalToConstant: 260),
            mediaPanel.bottomAnchor.constraint(equalTo: timelineLine.topAnchor),
            mediaLine.topAnchor.constraint(equalTo: mediaPanel.topAnchor),
            mediaLine.bottomAnchor.constraint(equalTo: mediaPanel.bottomAnchor),
            mediaLine.leadingAnchor.constraint(equalTo: mediaPanel.trailingAnchor),
            mediaLine.widthAnchor.constraint(equalToConstant: 1),

            preview.topAnchor.constraint(equalTo: comparisonPane.bottomAnchor),
            preview.leadingAnchor.constraint(equalTo: mediaLine.trailingAnchor),
            preview.bottomAnchor.constraint(equalTo: timelineLine.topAnchor),
            // 预览至少 480 宽；属性栏 300，可缩到 260（10 第 4.2 节）
            preview.widthAnchor.constraint(greaterThanOrEqualToConstant: 480).with(priority: .defaultHigh),
            propertiesLine.topAnchor.constraint(equalTo: preview.topAnchor),
            propertiesLine.bottomAnchor.constraint(equalTo: preview.bottomAnchor),
            propertiesLine.leadingAnchor.constraint(equalTo: preview.trailingAnchor),
            propertiesLine.widthAnchor.constraint(equalToConstant: 1),
            properties.topAnchor.constraint(equalTo: preview.topAnchor),
            properties.bottomAnchor.constraint(equalTo: preview.bottomAnchor),
            properties.leadingAnchor.constraint(equalTo: propertiesLine.trailingAnchor),
            properties.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            properties.widthAnchor.constraint(equalToConstant: 300).with(priority: .init(700)),
            properties.widthAnchor.constraint(greaterThanOrEqualToConstant: 260),

            timelineLine.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            timelineLine.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            timelineLine.heightAnchor.constraint(equalToConstant: 1),
            timeline.topAnchor.constraint(equalTo: timelineLine.bottomAnchor),
            timeline.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            timeline.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            timeline.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            // 时间线区占窗口高度的 42%，最少 240（10 第 4.2 节）
            timeline.heightAnchor.constraint(equalTo: root.heightAnchor, multiplier: 0.42).with(priority: .defaultHigh),
            timeline.heightAnchor.constraint(greaterThanOrEqualToConstant: 240),
        ])
        view = root
        watchSaves()
        // 先订变更流，再取第一份：中间有提交也漏不掉
        follow = DocumentFollower.start(engine) { [weak self] in self?.engineChanged($0) }
        drafts = DocumentFollower.startDrafts(engine) { [weak self] in self?.timeline.refresh() }
        loadMedia()
        if let cover = work.cover { model.loadCover(cover) { [weak self] in self?.preview.showCover($0) } }
        preview.refresh(engine)
        timeline.refresh()
        refreshUndo()
        comparisons.changed = { [weak self] in self?.renderComparison() }
        comparisonPane.onPreview = { [weak self] draft, at in
            guard let self else { return }
            if let at { self.playheadMoved(at) }
            self.preview.refresh(self.engine, draft: draft, at: at)
        }
        comparisonPane.onPlay = { [weak self] in self?.preview.togglePlay() }
        comparisonPane.onDecision = { [weak self] adopt in self?.decideComparison(adopt) }
        comparisons.restore(at: 0)
    }

    /// 主线提交了（界面的命令、撤销重做、导入，外接 Agent 的建议并进来，包括排过队的）：时间线变了才重组预览，
    /// 重切时间线（属性栏跟着切片走）、更新撤销重做；素材表变了才重读素材栏。
    private func engineChanged(_ update: DocumentFollower.Update) {
        comparisons.update(seq: update.change.seq)
        journal.changed(seq: update.change.seq)
        if listing.changed(to: update.assets) { loadMedia() }
        if DocumentFollower.redraws(update.change) { preview.refresh(engine) }
        timeline.refresh()
        refreshUndo()
    }

    /// 预览每次出了画面后调，参数是预览区（测试模式下报给冒烟脚本）。
    var onPreviewShown: (@MainActor (NSView) -> Void)? {
        didSet {
            let f = onPreviewShown
            preview.onShown = { [weak preview] in if let preview { f?(preview) } }
        }
    }

    /// 回首页、退出时存的封面帧：记下播放头，按文档取那一帧（CoverFrame），不看预览这时有没有画面。
    func coverFrame() -> Task<Data?, Never> {
        let engine = self.engine, at = preview.currentTime, grabber = self.grabber
        return Task.detached { await CoverFrame.take(engine, at: at, grab: CoverFrame.grab(grabber)) }
    }

    /// 让预览按现在的文档重组一次（测试钩子造「重组还在飞就回首页、退出」用）。
    func reloadPreview() { preview.refresh(engine) }

    /// 离开编辑页前：先收起正在输入的文字框（它在结束编辑时发改字，要赶在命令链收口之前排上），再停预览。
    func tearDown() {
        view.window?.makeFirstResponder(nil)
        exportControl.cancel()
        follow?.cancel()
        drafts?.cancel()
        closeJournal()
        comparisons.clear()
        preview.tearDown()
    }

    private func buildTopBar() -> TopBar {
        let bar = TopBar()
        let back = Theme.iconButton("chevron.left", label: UIText.back, target: self, action: #selector(back(_:)))
        let name = nameLabel
        name.toolTip = work.name
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let undo = Theme.iconButton("arrow.uturn.backward", label: UIText.undoHint(nil), target: self,
                                    action: #selector(undo(_:)))
        let redo = Theme.iconButton("arrow.uturn.forward", label: UIText.redoHint(nil), target: self,
                                    action: #selector(redo(_:)))
        undo.isEnabled = false
        redo.isEnabled = false
        undoButton = undo
        redoButton = redo
        let record = Theme.button(UIText.record, target: self, action: #selector(toggleJournal))
        exportControl.onFinish = { [weak self] in self?.exportFinished($0) }
        let left = NSStackView(views: [back, name, saveState, undo, redo])
        left.spacing = 12
        left.setCustomSpacing(16, after: saveState)
        left.setCustomSpacing(4, after: undo)
        let toggle = Theme.button("助手", target: self, action: #selector(toggleAssistant(_:)))
        assistantButton = toggle
        let right = NSStackView(views: [record, toggle, exportControl])
        right.spacing = 8
        for v in [left, right] {
            v.translatesAutoresizingMaskIntoConstraints = false
            bar.addSubview(v)
        }
        NSLayoutConstraint.activate([
            left.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: Theme.trafficLightInset),
            left.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            right.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -16),
            right.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            left.trailingAnchor.constraint(lessThanOrEqualTo: right.leadingAnchor, constant: -16),
        ])
        return bar
    }

    private func addSidePanel(_ pane: NSView) {
        pane.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(pane)
        NSLayoutConstraint.activate([
            pane.topAnchor.constraint(equalTo: properties.topAnchor),
            pane.bottomAnchor.constraint(equalTo: properties.bottomAnchor),
            pane.leadingAnchor.constraint(equalTo: properties.leadingAnchor),
            pane.trailingAnchor.constraint(equalTo: properties.trailingAnchor),
        ])
    }

    @objc private func toggleJournal() {
        if journalView != nil { closeJournal(); return }
        restoreAssistant = assistantView?.isHidden == false
        assistantView?.isHidden = true
        assistantButton?.title = "助手"
        properties.isHidden = true
        let pane = NSHostingView(rootView: JournalPanel(page: journal) { [weak self] in self?.closeJournal() })
        pane.sizingOptions = []
        journalView = pane
        addSidePanel(pane)
        journal.open()
    }

    private func closeJournal() {
        guard let pane = journalView else { return }
        journal.close()
        pane.removeFromSuperview()
        journalView = nil
        properties.isHidden = restoreAssistant
        assistantView?.isHidden = !restoreAssistant
        assistantButton?.title = restoreAssistant ? "收起助手" : "助手"
    }

    @objc private func toggleAssistant(_ sender: NSButton) {
        if journalView != nil {
            closeJournal()
            if restoreAssistant { return }
        }
        if assistantView == nil {
            var assistant = assistantPane
            assistant.send = { [weak self] in self?.sendAssistantPrompt() }
            let body = NSHostingView(rootView: assistant)
            body.sizingOptions = []
            assistant.model.threeVersions = false
            let mode = NSButton(checkboxWithTitle: "出三版", target: self, action: #selector(toggleThreeVersions(_:)))
            mode.toolTip = "一句话生成三个剪辑候选，等你选一版采用"
            let pane = Theme.fill(Theme.panel)
            pane.addSubview(mode)
            pane.addSubview(body)
            pane.pin(mode, top: 8, leading: 12, trailing: nil, bottom: nil)
            pane.pin(body, top: nil)
            body.topAnchor.constraint(equalTo: mode.bottomAnchor, constant: 2).isActive = true
            addSidePanel(pane)
            pane.isHidden = true
            assistantView = pane
        }
        guard let pane = assistantView else { return }
        pane.isHidden.toggle()
        properties.isHidden = !pane.isHidden
        sender.title = pane.isHidden ? "助手" : "收起助手"
    }

    @objc private func toggleThreeVersions(_ sender: NSButton) {
        assistantPane.model.threeVersions = sender.state == .on
    }

    func sendAssistantPrompt() {
        let at = max(0, preview.currentTime)
        let end = at + min(Team.maxWindow, Ticks.max - at)
        let selection = timeline.canvas.selection.map { TeamSelection.clips([$0]) } ?? .window(at..<end)
        assistantPane.model.send(comparison: comparisons, selection: selection, at: at)
    }

    private func renderComparison() {
        let visible = !comparisons.columns.isEmpty
        comparisonPane.isHidden = !visible
        comparisonHeight.constant = visible ? 154 : 0
        comparisonPane.render()
        for index in comparisons.columns.indices {
            comparisons.thumbnail(index) { [grabber] doc, at in
                try await grabber.frame(doc, at: at, maxDimension: 240).data
            }
        }
    }

    private func decideComparison(_ adopt: Bool) {
        guard adopt ? comparisons.canAdopt : comparisons.canDiscard else { return }
        outstanding += 1
        comparisons.decide(queue, adopt: adopt) { [weak self] finished in
            guard let self else { return }
            self.landed()
            if finished {
                self.preview.refresh(self.engine)
                if adopt { self.banner.show("已采用所选版，可撤销", tone: .info) }
            }
        }
    }

    // MARK: 时间线、撤销重做

    private func wireTimeline() {
        timeline.onIntent = { [weak self] in self?.perform($0) }
        properties.onIntent = { [weak self] in self?.timeline.send($0) }
        timeline.onInfo = { [weak self] fetch, selected in
            self?.properties.show(selected, duration: fetch.slice.duration, clips: fetch.clipCount,
                                  frame: fetch.slice.frame)
        }
        timeline.onSeek = { [weak self] in self?.seek($0) }
        properties.onSeek = { [weak self] in self?.seek($0) }
        timeline.onTogglePlay = { [weak self] in self?.preview.togglePlay() }
        timeline.onDecide = { [weak self] id, adopt in self?.decide(id, adopt: adopt) }
        timeline.review.onPreview = { [weak self] id, at in
            guard let self else { return }
            if let at { self.playheadMoved(at) }
            self.preview.refresh(self.engine, draft: id, at: at)
        }
        preview.onTime = { [weak self] in self?.playheadMoved($0) }
    }

    /// 用户挪了播放头（时间线上点、拖，属性栏的上一个、下一个关键帧）：预览跳过去，时间线、属性栏跟着。
    private func seek(_ t: Ticks) {
        preview.seek(to: t)
        playheadMoved(t)
    }

    private func playheadMoved(_ t: Ticks) {
        timeline.setPlayhead(t)
        properties.setPlayhead(t)
    }

    /// 时间线的一个意图排进命令链：轮到时按当前文档定位、以 user 身份执行。做完（成没成）告诉时间线。
    private func perform(_ intent: TimelineIntent) {
        outstanding += 1
        queue.enqueue(intent) { [weak self] outcome in
            Task { @MainActor in
                guard let self else { return }
                self.timeline.commandFinished(ok: outcome == .done) // 预览、属性栏、撤销按钮跟着变更流刷新
                switch outcome {
                case .done: LaunchProbe.shared.mark("cut_saved") // 命令返回时已落盘
                case .dropped(let why):
                    self.properties.effects.revert()
                    self.banner.show(UIText.editDropped(why), tone: .info)
                case .failed(let why), .partly(let why): // 意图不会做一半，partly 只有采用组队的一版时有
                    self.properties.effects.revert()
                    if !SaveStatus.explains(why) { self.banner.show(UIText.editFailed(why), tone: .error) }
                }
                self.landed()
            }
        }
    }

    @objc func undo(_ sender: Any?) { step(redo: false) }
    @objc func redo(_ sender: Any?) { step(redo: true) }

    /// 撤销或重做一步（执行者 user），排在还没做完的命令后面。
    private func step(redo: Bool) {
        outstanding += 1
        queue.enqueueUndo(redo: redo) { [weak self] outcome in
            Task { @MainActor in
                guard let self else { return }
                if case .failed(let why) = outcome, !SaveStatus.explains(why) {
                    self.banner.show(UIText.undoFailed(why), tone: .error)
                }
                self.landed()
            }
        }
    }

    /// 审阅条上采用或丢掉一份建议（执行者 user），排在还没做完的命令后面。采用了提示能撤销。做完马上重取一次
    /// （没做成时草稿可能没有事件），按钮随之放开；草稿事件随后也会来。
    private func decide(_ id: Int64, adopt: Bool) {
        let item = timeline.review.item.flatMap { $0.id == id ? $0 : nil }
        let title = item?.title ?? "", round = item?.isVersion == true ? item?.team?.round : nil
        outstanding += 1
        queue.enqueueReview(id, adopt: adopt, round: round) { [weak self] outcome in
            Task { @MainActor in
                guard let self else { return }
                switch outcome {
                case .done where adopt:
                    self.banner.show(round == nil ? UIText.reviewAdopted(title) : UIText.reviewAdoptedVersion(title),
                                     tone: .info)
                case .done: break
                case .dropped(let why), .failed(let why):
                    if !SaveStatus.explains(why) { self.banner.show(UIText.reviewFailed(why), tone: .error) }
                case .partly(let why): self.banner.show(why, tone: .error)
                }
                self.timeline.review.decided()
                self.timeline.refresh()
                self.landed()
            }
        }
    }

    /// 一条命令的结果界面收到了。
    private func landed() {
        outstanding -= 1
        guard outstanding == 0 else { return }
        let waiters = idleWaiters
        idleWaiters = []
        for w in waiters { w.resume() }
    }

    /// 撤销、重做按钮：没有可撤销的就灰掉；提示写栈顶是哪一步（「撤销：分割片段 ⌘Z」，11 S3）。
    private func refreshUndo() {
        let engine = engine
        Task { @MainActor [weak self] in
            let (u, r) = (await engine.undoTop, await engine.redoTop)
            guard let self else { return }
            self.canUndo = u != nil
            self.canRedo = r != nil
            for (button, on, hint) in [(self.undoButton!, u != nil, UIText.undoHint(u?.action)),
                                       (self.redoButton!, r != nil, UIText.redoHint(r?.action))] {
                button.isEnabled = on
                button.toolTip = hint
                button.setAccessibilityLabel(hint)
            }
        }
    }

    /// 菜单里的撤销、重做跟着按钮走（属性栏里的文字框在编辑时由它自己的撤销接管）。
    @objc func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(undo(_:)): canUndo
        case #selector(redo(_:)): canRedo
        default: true
        }
    }

    /// 等排着的命令都做完、时间线换上做完之后的切片（测试钩子用）。
    func settled() async {
        if outstanding > 0 { await withCheckedContinuation { idleWaiters.append($0) } }
        await timeline.settled()
    }

    // MARK: 素材

    /// 改名成功后更新顶栏。
    func renamed(_ name: String) {
        nameLabel.stringValue = name
        nameLabel.toolTip = name
        exportControl.workName = name
    }

    @objc func back(_ sender: Any?) { onBack() }
}
