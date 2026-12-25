// 时间线区：工具条（10 第 4.6 节：选择、剃刀、分割、删除、波纹删除、加文字；波纹、吸附开关；缩放滑块、
// 适合窗口）、审阅条（有待审的建议时出现，ReviewStrip）加画布（TimelineView）。
//
// 切片从这里取（待审的建议顺带一起取）：文档变了、或者视图滚出了切片左右各一屏的余量、或者缩放变了，就在后台任务里取一次文档、
// 切出要的那一段、马上放掉文档（#138：界面不长期拿文档副本，免得下一条命令写时复制）。同一时刻只取一份，
// 取的时候又要了，取完再来一次（只追最新）；新切片回来前画旧的。
import AppKit
import Kernel

/// 取一次文档得到的东西：切片，选中的片段（可能不在切片里），全工程的片段数，审阅条上要审的那份建议。
struct TimelineFetch: Sendable {
    let slice: TimelineSlice
    let selected: PlacedClip?
    let clipCount: Int
    var review: (item: ReviewItem, queued: Int)?
}

@MainActor
final class TimelinePane: FillView {
    let canvas = TimelineView()
    let review = ReviewStrip()
    private var reviewHeight: NSLayoutConstraint!
    private let engine: Engine
    private var toolButtons: [(TimelineView.Tool, NSButton)] = []
    private var rippleButton: NSButton!
    private var snapButton: NSButton!
    private let zoomSlider = NSSlider()

    private var fetching = false
    private var again = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    /// 切当前切片时的缩放；缩放变了要重切（抽样的疏密跟着缩放走）。
    private var slicedAt: Double = 0
    /// 发出去的意图几个、做完（成没成）几个：切片是在全部做完之后取的，才收起松手时的预览。
    private var issued = 0
    private var finished = 0
    private(set) var last: TimelineFetch?

    /// 用户的一个操作：编辑页换成命令交给引擎。
    var onIntent: (@MainActor (TimelineIntent) -> Void)?
    /// 选中的片段或作品概况变了（属性栏）。
    var onInfo: (@MainActor (TimelineFetch, PlacedClip?) -> Void)?
    var onSeek: (@MainActor (Ticks) -> Void)? {
        get { canvas.onSeek }
        set { canvas.onSeek = newValue }
    }
    var onTogglePlay: (@MainActor () -> Void)? {
        get { canvas.onTogglePlay }
        set { canvas.onTogglePlay = newValue }
    }
    /// 审阅条上点了采用（true）或丢掉（false）。
    var onDecide: (@MainActor (Int64, Bool) -> Void)? {
        get { review.onDecide }
        set { review.onDecide = newValue }
    }

    init(engine: Engine) {
        self.engine = engine
        super.init(frame: .zero)
        color = Theme.panel
        translatesAutoresizingMaskIntoConstraints = false
        let bar = buildToolbar()
        let line = Theme.separator()
        for v in [bar, line, review, canvas] { addSubview(v) }
        reviewHeight = review.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: topAnchor),
            bar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            bar.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            bar.heightAnchor.constraint(equalToConstant: 36),
            line.topAnchor.constraint(equalTo: bar.bottomAnchor),
            line.leadingAnchor.constraint(equalTo: leadingAnchor),
            line.trailingAnchor.constraint(equalTo: trailingAnchor),
            line.heightAnchor.constraint(equalToConstant: 1),
            review.topAnchor.constraint(equalTo: line.bottomAnchor),
            review.leadingAnchor.constraint(equalTo: leadingAnchor),
            review.trailingAnchor.constraint(equalTo: trailingAnchor),
            reviewHeight,
            canvas.topAnchor.constraint(equalTo: review.bottomAnchor),
            canvas.leadingAnchor.constraint(equalTo: leadingAnchor),
            canvas.trailingAnchor.constraint(equalTo: trailingAnchor),
            canvas.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        canvas.onIntent = { [weak self] in self?.send($0) }
        canvas.onViewport = { [weak self] in self?.viewportChanged() }
        canvas.onTool = { [weak self] _ in self?.syncButtons() }
        canvas.onSelect = { [weak self] in self?.selectionChanged($0) }
        canvas.onFit = { [weak self] in self?.fit(nil) }
        syncButtons()
    }
    required init?(coder: NSCoder) { fatalError("不用 nib") }

    private func buildToolbar() -> NSStackView {
        func icon(_ symbol: String, _ label: String, _ action: Selector) -> NSButton {
            Theme.iconButton(symbol, label: label, target: self, action: action)
        }
        let select = icon("cursorarrow", UIText.toolSelect, #selector(pickSelect(_:)))
        let razor = icon("scissors", UIText.toolRazor, #selector(pickRazor(_:)))
        toolButtons = [(.select, select), (.razor, razor)]
        let split = icon("square.split.2x1", UIText.split, #selector(split(_:)))
        let delete = icon("trash", UIText.delete, #selector(delete(_:)))
        let ripple = icon("delete.backward", UIText.rippleDelete, #selector(rippleDelete(_:)))
        let text = icon("text.badge.plus", UIText.addText, #selector(addText(_:)))
        rippleButton = icon("arrow.right.to.line", UIText.rippleToggle, #selector(toggleRipple(_:)))
        snapButton = icon("arrow.right.and.line.vertical.and.arrow.left", UIText.snapToggle, #selector(toggleSnap(_:)))
        let fit = icon("arrow.left.and.right.square", UIText.fitWindow, #selector(fit(_:)))
        zoomSlider.minValue = log10(TimelineScale.minPointsPerSecond)
        zoomSlider.maxValue = log10(TimelineScale.maxPointsPerSecond)
        zoomSlider.controlSize = .small
        zoomSlider.target = self
        zoomSlider.action = #selector(zoomSlid(_:))
        zoomSlider.toolTip = UIText.zoom
        zoomSlider.setAccessibilityLabel(UIText.zoom)
        zoomSlider.translatesAutoresizingMaskIntoConstraints = false
        zoomSlider.widthAnchor.constraint(equalToConstant: 140).isActive = true
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let bar = NSStackView(views: [select, razor, split, delete, ripple, text, rippleButton, snapButton, spacer,
                                      zoomSlider, fit])
        bar.spacing = 6
        bar.setCustomSpacing(16, after: razor)
        bar.setCustomSpacing(16, after: text)
        bar.translatesAutoresizingMaskIntoConstraints = false
        return bar
    }

    /// 按下为开：开着的工具和开关用主色，不用文字表示状态（10 第 4.6 节）。
    private func syncButtons() {
        for (tool, b) in toolButtons { b.contentTintColor = canvas.tool == tool ? Theme.foreground : Theme.muted }
        rippleButton.contentTintColor = canvas.ripple ? Theme.primary : Theme.muted
        snapButton.contentTintColor = canvas.snapping ? Theme.primary : Theme.muted
        zoomSlider.doubleValue = log10(canvas.scale.pointsPerSecond)
    }

    @objc func pickSelect(_ sender: Any?) { canvas.tool = .select }
    @objc func pickRazor(_ sender: Any?) { canvas.tool = .razor }
    @objc func split(_ sender: Any?) { canvas.splitAtPlayhead() }
    @objc func delete(_ sender: Any?) { canvas.deleteSelection(ripple: false) }
    @objc func rippleDelete(_ sender: Any?) { canvas.deleteSelection(ripple: true) }
    @objc func addText(_ sender: Any?) {
        send(.addText(at: canvas.playhead, text: UIText.newTitleText))
    }
    @objc func toggleRipple(_ sender: Any?) {
        canvas.ripple.toggle()
        syncButtons()
    }
    @objc func toggleSnap(_ sender: Any?) {
        canvas.snapping.toggle()
        syncButtons()
    }
    @objc func zoomSlid(_ sender: Any?) {
        let factor = pow(10, zoomSlider.doubleValue) / canvas.scale.pointsPerSecond
        canvas.scale = canvas.scale.zoomed(by: factor, at: canvas.scale.x(canvas.playhead))
    }
    @objc func fit(_ sender: Any?) {
        canvas.scale = .fit(duration: last?.slice.duration ?? 0, width: canvas.clipWidth)
    }

    // MARK: 切片

    /// 发一个意图（时间线自己的，和属性栏的改字）：编辑页换成命令。
    func send(_ intent: TimelineIntent) {
        issued += 1
        onIntent?(intent)
    }

    /// 编辑页报：发出去的一条命令做完了。没做成就收起松手时的预览；做成了重切。
    func commandFinished(ok: Bool) {
        finished += 1
        if !ok { canvas.dropCommitted() }
        refresh()
    }

    private func viewportChanged() {
        syncButtons()
        guard let last else { return refresh() }
        if !last.slice.covers(canvas.visibleRange) || canvas.scale.pointsPerSecond != slicedAt { refresh() }
    }

    private func selectionChanged(_ id: String?) {
        guard let last else { return }
        if let id {
            if let hit = last.slice.clip(id) { onInfo?(last, PlacedClip(track: hit.track.id, item: hit.clip)) } else { refresh() }
        } else {
            onInfo?(last, nil)
        }
    }

    /// 文档变了（界面的命令、外接 Agent 的提交、撤销重做）或视图要的范围变了：重切，顺带重取待审的建议。
    func refresh() {
        if fetching {
            again = true
            return
        }
        fetching = true
        let engine = engine
        let range = TimelineSlice.wanted(for: canvas.visibleRange)
        let columns = Int(canvas.clipWidth * 3)
        let selected = canvas.selection
        let after = finished
        slicedAt = canvas.scale.pointsPerSecond
        Task { @MainActor in
            let fetch = await Task.detached {
                // 文档副本只活在这个任务里：切完就放
                let doc = await engine.document()
                var fetch = TimelineFetch(slice: TimelineSlice.make(doc, range: range, columns: columns),
                                          selected: selected.flatMap { TimelineSlice.placed(doc, $0) },
                                          clipCount: doc.clipCount)
                fetch.review = await engine.currentReviewItem()
                return fetch
            }.value
            fetching = false
            apply(fetch, asked: selected, settled: after >= issued)
            if again {
                again = false
                refresh()
            } else if after >= issued {
                let w = waiters
                waiters = []
                for c in w { c.resume() }
            }
        }
    }

    private func apply(_ fetch: TimelineFetch, asked: String?, settled: Bool) {
        let wasEmpty = (last?.slice.duration ?? 0) == 0
        last = fetch
        canvas.show(fetch.slice, settled: settled)
        showReview(fetch)
        if let asked, canvas.selection == asked, fetch.selected == nil {
            canvas.selection = nil // 选中的片段没了（删掉了、撤销掉了）；onSelect 会报给属性栏
        } else if canvas.selection == asked {
            onInfo?(fetch, fetch.selected)
        } else {
            selectionChanged(canvas.selection) // 取的时候又换了选中
        }
        // 空作品第一次有了片段：整条放进窗口
        if wasEmpty, fetch.slice.duration > 0 {
            canvas.scale = .fit(duration: fetch.slice.duration, width: canvas.clipWidth)
        }
    }

    /// 审阅条出现、收起时高度展开、收起（180 毫秒，11 第 7 节）。
    private func showReview(_ fetch: TimelineFetch) {
        review.show(fetch.review, frame: fetch.slice.frame)
        let height = review.isHidden ? 0 : ReviewStrip.height
        guard reviewHeight.constant != height else { return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            reviewHeight.animator().constant = height
        }
    }

    /// 等发出去的命令都做完、切片也换成了做完之后的（测试钩子用）。
    func settled() async {
        if !fetching, finished >= issued, last != nil { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    /// 播放头（预览的当前时间）。
    func setPlayhead(_ t: Ticks) { canvas.playhead = t }
}
