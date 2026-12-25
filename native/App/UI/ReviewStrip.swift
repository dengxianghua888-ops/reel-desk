// 审阅条（11 A7 的第一版，U-4a）：有待审的建议时出现在时间线工具条下面，高 32，紫色。同一时间只审一份
// （最早的那份，其余写「还有 n 份排着」）。条上是标题、谁提的、几步，「改了什么」弹出一步一行的清单，
// 「采用」整份并进作品（一步撤销），「丢掉」不要这份。采用、丢掉交给编辑页排进命令链，执行者 user。过期了
// （被你改过）条子转琥珀色，写明几处，采用灰掉、只能丢掉。显示什么由 ReviewItems 算，这里只摆。
import AppKit
import Kernel

@MainActor
final class ReviewStrip: FillView {
    static let height: CGFloat = 32

    private let mark = NSImageView()
    private let title = Theme.label("", size: 13, weight: .medium)
    private let meta = Theme.label("", size: 12, color: Theme.muted)
    private let note = Theme.label("", size: 12, color: Theme.warning)
    private var changesButton: NSButton!
    private var previewButton: NSButton!
    private var showingSuggestion = false
    var onPreview: (@MainActor (Int64?, Ticks?) -> Void)?
    private var discardButton: NSButton!
    private var adoptButton: NSButton!
    private let list = ReviewChangeList()
    private(set) var item: ReviewItem?
    /// 点了采用或丢掉、编辑页还没报做完的那份：按钮先灰着，免得点两次。
    private var deciding: Int64?

    /// 采用（true）或丢掉（false）这份建议：编辑页排进命令链。
    var onDecide: (@MainActor (Int64, Bool) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        isHidden = true
        mark.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil)
        mark.contentTintColor = Theme.proposal
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        changesButton = small(UIText.reviewChanges, #selector(showChanges(_:)))
        previewButton = small("看建议", #selector(togglePreview))
        previewButton.isHidden = true
        note.lineBreakMode = .byTruncatingTail
        note.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        discardButton = small(UIText.reviewDiscard, #selector(discard(_:)))
        discardButton.toolTip = UIText.reviewDiscardTip
        adoptButton = small(UIText.reviewAdopt, #selector(adopt(_:)))
        adoptButton.bezelColor = Theme.proposal
        adoptButton.toolTip = UIText.reviewAdoptTip
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let row = NSStackView(views: [mark, title, meta, note, changesButton, previewButton, spacer, discardButton, adoptButton])
        row.spacing = 8
        row.setCustomSpacing(12, after: note)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError("不用 nib") }

    private func small(_ text: String, _ action: Selector) -> NSButton {
        let b = Theme.button(text, target: self, action: action)
        b.controlSize = .small
        b.font = Theme.font(12)
        return b
    }

    /// 显示当前要审的那份（nil 时收起）。`frame` 是界面的一帧，清单里的时间码按它。
    func show(_ current: (item: ReviewItem, queued: Int)?, frame: Ticks) {
        if item?.id != current?.item.id || (current?.item.stale ?? 0) > 0 { showSuggestion(false) }
        list.frame = frame
        guard let (item, queued) = current else {
            self.item = nil
            isHidden = true
            list.close()
            return
        }
        if item != self.item { list.show(item) }
        self.item = item
        isHidden = false
        let stale = item.stale > 0
        color = (stale ? Theme.warning : Theme.proposal).withAlphaComponent(0.16)
        title.stringValue = item.title
        title.toolTip = item.title
        meta.stringValue = UIText.reviewFrom(item.author, steps: item.steps.count)
            + (item.isVersion ? " · " + UIText.reviewVersion(item.team!.index, of: item.team!.total) : "")
            + (queued > 0 ? " · " + UIText.reviewQueued(queued) : "")
        adoptButton.title = item.isVersion ? UIText.reviewAdoptVersion : UIText.reviewAdopt
        adoptButton.toolTip = item.isVersion ? UIText.reviewAdoptVersionTip : UIText.reviewAdoptTip
        note.stringValue = stale && item.styleStart != nil ? StyleCardTrial.stale
            : stale ? UIText.reviewStale(item.stale) : item.styleNotes.first ?? ""
        note.toolTip = note.stringValue
        note.isHidden = note.stringValue.isEmpty
        previewButton.isHidden = stale || item.styleStart == nil
        changesButton.isEnabled = !item.steps.isEmpty
        enable()
    }

    /// 编辑页报：点过的采用或丢掉做完了（成没成都算），按钮放开。
    func decided() {
        deciding = nil
        enable()
    }

    private func enable() {
        let free = deciding == nil || deciding != item?.id
        adoptButton.isEnabled = free && (item?.stale ?? 1) == 0
        discardButton.isEnabled = free && item != nil
    }

    @objc private func adopt(_ sender: Any?) { decide(true) }
    @objc private func discard(_ sender: Any?) { decide(false) }

    private func decide(_ adopt: Bool) {
        guard let id = item?.id, (adopt ? adoptButton : discardButton).isEnabled else { return }
        deciding = id
        enable()
        onDecide?(id, adopt)
    }

    @objc private func togglePreview() { showSuggestion(!showingSuggestion) }

    private func showSuggestion(_ show: Bool) {
        guard show != showingSuggestion else { return }
        showingSuggestion = show
        previewButton.title = show ? "看原版" : "看建议"
        onPreview?(show ? item?.id : nil, show ? item?.styleStart : nil)
    }

    @objc private func showChanges(_ sender: NSButton) { list.toggle(from: sender) }

    /// 测试钩子用：像点了采用或丢掉；按钮灰着（没有建议、过期了不能采用、正在做）时不算。
    func click(adopt: Bool) -> Bool {
        guard (adopt ? adoptButton : discardButton).isEnabled else { return false }
        decide(adopt)
        return true
    }
}

/// 「改了什么」的弹出清单：时间码、动作、对象，一步一行。打开时才算（ReviewItems.changes，步数的平方，草稿最多
/// 500 步），在后台队列上算，不占主线程，也不占 Swift 并发的线程池；算的时候写「正在整理…」。换了一份建议就
/// 喊停、作废，算完的结果对不上现在这份也不上屏。
@MainActor
private final class ReviewChangeList: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    var frame: Ticks = TimelineSlice.defaultFrame {
        didSet { if frame != oldValue, popover.isShown { table.reloadData() } }
    }
    private var item: ReviewItem?
    private var rows: [ReviewChange] = []
    /// `rows` 是哪一份的；还没算好为 nil。
    private var rowsFor: ReviewItem?
    private var running: StopFlag?
    private let popover = NSPopover()
    private let table = NSTableView()
    private let pending = Theme.label(UIText.reviewListing, size: 12, color: Theme.muted)
    private let columns: [(String, CGFloat)] = [("time", 96), ("action", 96), ("object", 240)]

    override init() {
        super.init()
        for (id, width) in columns {
            let c = NSTableColumn(identifier: .init(id))
            c.width = width
            table.addTableColumn(c)
        }
        table.headerView = nil
        table.rowHeight = 22
        table.usesAlternatingRowBackgroundColors = true
        table.dataSource = self
        table.delegate = self
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        pending.translatesAutoresizingMaskIntoConstraints = false
        let box = NSView()
        box.addSubview(scroll)
        box.addSubview(pending)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: box.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: box.bottomAnchor),
            pending.centerXAnchor.constraint(equalTo: box.centerXAnchor),
            pending.centerYAnchor.constraint(equalTo: box.centerYAnchor),
        ])
        let host = NSViewController()
        host.view = box
        popover.contentViewController = host
        popover.behavior = .transient
    }

    /// 换成这一份：前一份没算完的喊停；开着时马上重算。
    func show(_ item: ReviewItem) {
        self.item = item
        running?.stop()
        running = nil
        rows = []
        rowsFor = nil
        if popover.isShown { compute(item) }
        reload()
        let rowCount = item.steps.count + item.styleNotes.count
        popover.contentSize = NSSize(width: 460, height: min(CGFloat(rowCount) * 24 + 8, 320))
    }

    func toggle(from button: NSView) {
        if popover.isShown { return close() }
        if let item, rowsFor != item, running == nil { compute(item) }
        reload()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .maxY)
    }

    func close() { popover.performClose(nil) }

    private func compute(_ item: ReviewItem) {
        let flag = StopFlag()
        running = flag
        DispatchQueue.global(qos: .userInitiated).async {
            let rows = ReviewItems.changes(item, stop: { flag.stopped })
            DispatchQueue.main.async {
                MainActor.assumeIsolated { [weak self] in
                    guard let self, !flag.stopped, self.item == item else { return }
                    self.running = nil
                    self.rows = rows
                    self.rowsFor = item
                    self.reload()
                }
            }
        }
    }

    private func reload() {
        pending.isHidden = rowsFor != nil || item?.steps.isEmpty != false
        table.reloadData()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard let column, rows.indices.contains(row) else { return nil }
        let c = rows[row]
        let text: String
        switch column.identifier.rawValue {
        case "time": text = c.at.map { Timecode.string($0, frame: frame) } ?? UIText.reviewNoPlace
        case "action": text = c.action
        default: text = c.object
        }
        let label = Theme.label(text, size: 12, color: column.identifier.rawValue == "object" ? Theme.muted : Theme.foreground)
        label.lineBreakMode = .byTruncatingMiddle
        label.toolTip = text
        return label
    }
}

/// 后台算清单时用来喊停（换了一份建议）。
private final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func stop() { lock.withLock { value = true } }
    var stopped: Bool { lock.withLock { value } }
}
