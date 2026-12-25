// 首页：顶栏（应用名、「导入旧作品…」、「新建作品」主按钮）和作品列表。「导入旧作品…」有旧库才出现，每次进
// 首页查一次（LegacyEntry.swift）。列表用 AppKit 表格（V1：比 SwiftUI 列表冷启动快
// 约 50 毫秒），只建看得见的行。状态：读取中（超过 1 秒才显示）、等待磁盘授权（横幅）、出错（横幅加重试）、
// 空（一句话加一个按钮）、有作品。双击或回车打开作品；右键菜单：打开、改名、移到最近删除。
// 每行先贴封面帧（回首页时存的，V1 定法）：看得见的行才在作品库的门上读图，读过的留在内存里。
import AppKit

@MainActor
final class HomeViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private let model: AppModel
    private let onOpen: @MainActor (WorkRow) -> Void
    private let onNew: @MainActor () -> Void
    /// 点了「导入旧作品…」（AppDelegate 查旧版在不在跑、弹表单）。
    var onImportLegacy: (@MainActor () -> Void)?
    /// 右键菜单的改名、移到最近删除（AppDelegate 弹对话框、调作品库）。
    var onRename: (@MainActor (WorkRow) -> Void)?
    var onDelete: (@MainActor (WorkRow) -> Void)?
    /// 某一行贴上了封面（测试模式下冒烟靠它核对）。
    var onCoverShown: (@MainActor (String) -> Void)?
    private let table = WorkTableView()
    private let scroll = NSScrollView()
    private let banner = Banner()
    private let empty = NSStackView()
    private let loading = Theme.label(UIText.loadingLibrary, color: Theme.muted)
    private var newButton: NSButton!
    private var legacyButton: NSButton!
    private var rows: [WorkRow] = []
    /// 横幅现在说的是哪件事：作品库读好了只收起「等磁盘」「读不出来」，不收「已移到最近删除」。
    private enum BannerKind { case none, waiting, failed, deleted }
    private var bannerKind = BannerKind.none
    /// 读过的封面，按作品 id；封面换了就丢掉那一张。
    private var covers: [String: NSImage] = [:]
    private var coversLoading: Set<String> = []

    init(model: AppModel, onOpen: @escaping @MainActor (WorkRow) -> Void, onNew: @escaping @MainActor () -> Void) {
        self.model = model
        self.onOpen = onOpen
        self.onNew = onNew
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("不用 nib") }

    override func loadView() {
        let root = Theme.fill(Theme.background)
        root.frame = NSRect(x: 0, y: 0, width: 1280, height: 800)

        let bar = TopBar()
        let title = Theme.label(UIText.appName, size: 16, weight: .semibold)
        newButton = Theme.primaryButton(UIText.newWork, target: self, action: #selector(newWork(_:)))
        bar.addSubview(title)
        bar.addSubview(newButton)
        legacyButton = Theme.button(UIText.legacyImport, target: self, action: #selector(importLegacy(_:)))
        legacyButton.toolTip = UIText.legacyImportTip
        legacyButton.isHidden = true
        bar.addSubview(legacyButton)
        root.pin(bar, bottom: nil)
        let line = Theme.separator()
        root.addSubview(line)
        root.addSubview(banner)

        let column = NSTableColumn(identifier: .init("work"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = 52
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.backgroundColor = Theme.background
        table.style = .plain
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(openClicked(_:))
        table.setAccessibilityLabel(UIText.appName)
        table.onClick = { LaunchProbe.shared.clickHandled() }
        table.onReturn = { [weak self] in self?.openSelected() }
        table.menu = buildRowMenu()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false

        empty.orientation = .vertical
        empty.spacing = 12
        empty.addArrangedSubview(Theme.label(UIText.noWorks, size: 16, color: Theme.muted))
        empty.addArrangedSubview(Theme.button(UIText.newWork, target: self, action: #selector(newWork(_:))))
        empty.translatesAutoresizingMaskIntoConstraints = false

        for v in [scroll, empty, loading] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
        }
        NSLayoutConstraint.activate([
            bar.heightAnchor.constraint(equalToConstant: Theme.topBarHeight),
            title.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: Theme.trafficLightInset),
            title.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            newButton.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -16),
            newButton.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            legacyButton.trailingAnchor.constraint(equalTo: newButton.leadingAnchor, constant: -8),
            legacyButton.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            line.topAnchor.constraint(equalTo: bar.bottomAnchor),
            line.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            line.heightAnchor.constraint(equalToConstant: 1),
            banner.topAnchor.constraint(equalTo: line.bottomAnchor),
            banner.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            banner.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: banner.bottomAnchor, constant: 8),
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            scroll.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            scroll.widthAnchor.constraint(lessThanOrEqualToConstant: 880),
            scroll.leadingAnchor.constraint(greaterThanOrEqualTo: root.leadingAnchor, constant: 24),
            // 低于窗口保持大小的优先级（500）：列表想占满宽度，但不许它反过来把窗口挤窄
            scroll.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -48).with(priority: .init(490)),
            empty.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: root.centerYAnchor),
            loading.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            loading.centerYAnchor.constraint(equalTo: root.centerYAnchor),
        ])
        view = root
        render()
    }

    /// 作品列表状态变了就调。
    func render() {
        guard isViewLoaded else { return }
        let state = model.listState
        var showLoading = false
        switch state {
        case .loading:
            // 1 秒内读出来就不显示「读取中」，免得闪（11 S14）；1 秒后由 FileGate 转成 .waiting
            if bannerKind != .deleted { dismissBanner() }
        case .waiting:
            showLoading = true
            if bannerKind != .waiting {
                bannerKind = .waiting
                banner.show(UIText.waitingDiskLibrary, actionTitle: UIText.openPrivacySettings) { openPrivacySettings() }
            }
        case .failed(let reason):
            bannerKind = .failed
            banner.show(UIText.libraryFailed(reason), tone: .error, actionTitle: UIText.retry) { [weak self] in
                self?.model.loadList()
            }
        case .loaded:
            if bannerKind == .waiting || bannerKind == .failed { dismissBanner() }
        }
        let works = model.works
        let changed = works != rows
        rows = works
        if changed { table.reloadData() }
        loading.isHidden = !showLoading
        // 作品库没读出来之前不能新建（不知道默认名该叫几）；不可用时悬停说明原因（11 1.1）
        let ready: Bool = { if case .loaded = state { return true }; return false }()
        newButton.isEnabled = ready
        newButton.toolTip = ready ? nil : UIText.loadingLibrary
        empty.isHidden = !(rows.isEmpty && ready)
        scroll.isHidden = rows.isEmpty
        if changed, !rows.isEmpty, view.window != nil { LaunchProbe.shared.listReloaded(table) }
    }

    /// 移到最近删除之后：横幅说清楚，带「撤销」（内核的 restore）。
    func showDeleted(_ w: WorkRow) {
        bannerKind = .deleted
        banner.show(UIText.movedToRecentlyDeleted(w.name), actionTitle: UIText.undo) { [weak self] in
            self?.dismissBanner()
            self?.model.restore(w.id) { _ in self?.select(w.id) }
        }
    }

    /// 出错的横幅（改名、删除、打开失败）。
    func showError(_ message: String) {
        bannerKind = .failed
        banner.show(message, tone: .error)
    }

    /// 打开作品等了超过 1 秒：多半在等作品库所在磁盘的授权。
    func showWaitingDisk() {
        bannerKind = .waiting
        banner.show(UIText.waitingDiskLibrary, actionTitle: UIText.openPrivacySettings) { openPrivacySettings() }
    }

    func dismissBanner() {
        bannerKind = .none
        banner.dismiss()
    }

    /// 选中的作品（菜单栏的改名、移到最近删除用）。
    var selectedWork: WorkRow? {
        rows.indices.contains(table.selectedRow) ? rows[table.selectedRow] : nil
    }

    /// 测试钩子用：表格现在的样子（一共几行、看得见哪几行、哪几行的封面读进来了），冒烟没等到封面时报。
    var tableDiagnosis: String {
        let visible = table.rows(in: table.visibleRect)
        return "行数 \(rows.count) 可见行 \(visible.location)..<\(visible.location + visible.length) "
            + "已读封面 \(covers.count) 在读 \(coversLoading.count)"
    }

    func select(_ id: String) {
        guard let i = rows.firstIndex(where: { $0.id == id }) else { return }
        table.selectRowIndexes(IndexSet(integer: i), byExtendingSelection: false)
        table.scrollRowToVisible(i)
    }

    /// 计时探针点哪里：第一行的中间；没有行就点列表区域的中间。
    func probeClickPoint() -> NSPoint? {
        guard isViewLoaded else { return nil }
        let rect = rows.isEmpty ? table.visibleRect : table.rect(ofRow: 0)
        let p = NSPoint(x: rect.midX, y: rect.midY)
        return table.convert(p, to: nil)
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        model.hasLegacyData { [weak self] in self?.legacyButton.isHidden = !$0 }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(table)
        if !rows.isEmpty { LaunchProbe.shared.listReloaded(table) } // 启动时列表常在进窗口前就填好了
    }

    // MARK: 动作

    @objc func newWork(_ sender: Any?) { onNew() }

    @objc private func importLegacy(_ sender: Any?) { onImportLegacy?() }

    @objc private func openClicked(_ sender: Any?) {
        guard table.clickedRow >= 0, table.clickedRow < rows.count else { return }
        onOpen(rows[table.clickedRow])
    }

    private func openSelected() {
        if let w = selectedWork { onOpen(w) }
    }

    private func buildRowMenu() -> NSMenu {
        let menu = NSMenu()
        for (title, action) in [(UIText.openWork, #selector(menuOpen(_:))), (UIText.renameWork, #selector(menuRename(_:))),
                                (UIText.moveToRecentlyDeleted, #selector(menuDelete(_:)))] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        return menu
    }

    /// 右键点的那一行。
    private var clickedWork: WorkRow? { rows.indices.contains(table.clickedRow) ? rows[table.clickedRow] : nil }

    @objc private func menuOpen(_ sender: Any?) { if let w = clickedWork { onOpen(w) } }
    @objc private func menuRename(_ sender: Any?) { if let w = clickedWork { onRename?(w) } }
    @objc private func menuDelete(_ sender: Any?) { if let w = clickedWork { onDelete?(w) } }

    // MARK: 表格

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = (tableView.makeView(withIdentifier: WorkCell.id, owner: nil) as? WorkCell) ?? WorkCell()
        let w = rows[row]
        cell.show(w, cover: covers[w.id])
        if covers[w.id] == nil, let path = w.cover { loadCover(w.id, path) }
        return cell
    }

    /// 某个作品的封面换了（刚回首页存的）。
    func coverChanged(_ id: String) {
        covers[id] = nil
        reloadRow(of: id)
    }

    private func loadCover(_ id: String, _ path: String) {
        guard coversLoading.insert(id).inserted else { return }
        model.loadCover(path) { [weak self] data in
            guard let self else { return }
            self.coversLoading.remove(id)
            guard let data, let image = NSImage(data: data) else { return }
            self.covers[id] = image
            self.reloadRow(of: id)
            self.onCoverShown?(id)
        }
    }

    private func reloadRow(of id: String) {
        guard let i = rows.firstIndex(where: { $0.id == id }) else { return }
        table.reloadData(forRowIndexes: IndexSet(integer: i), columnIndexes: IndexSet(integer: 0))
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { DarkRowView() }
}

/// 作品表格：回车打开；记第一次点击被处理完的时刻（计时探针用）。
final class WorkTableView: NSTableView {
    var onClick: (@MainActor () -> Void)?
    var onReturn: (@MainActor () -> Void)?

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        onClick?()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76 { onReturn?() } else { super.keyDown(with: event) }
    }
}

final class WorkCell: NSTableCellView {
    static let id = NSUserInterfaceItemIdentifier("WorkCell")
    private let name = Theme.label("", size: 14, weight: .medium)
    private let sub = Theme.label("", size: 12, color: Theme.muted)
    /// 封面帧缩略图，16:9；没有封面时是一块深灰。
    private let thumb = NSImageView()

    init() {
        super.init(frame: .zero)
        identifier = Self.id
        thumb.translatesAutoresizingMaskIntoConstraints = false
        thumb.imageScaling = .scaleProportionallyUpOrDown
        thumb.wantsLayer = true
        thumb.layer?.cornerRadius = 4
        thumb.layer?.masksToBounds = true
        thumb.layer?.backgroundColor = Theme.panel.cgColor
        addSubview(thumb)
        addSubview(name)
        addSubview(sub)
        NSLayoutConstraint.activate([
            thumb.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            thumb.centerYAnchor.constraint(equalTo: centerYAnchor),
            thumb.heightAnchor.constraint(equalToConstant: 40),
            thumb.widthAnchor.constraint(equalToConstant: 71),
            name.leadingAnchor.constraint(equalTo: thumb.trailingAnchor, constant: 12),
            name.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -16),
            name.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            sub.leadingAnchor.constraint(equalTo: name.leadingAnchor),
            sub.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -16),
            sub.topAnchor.constraint(equalTo: name.bottomAnchor, constant: 3),
        ])
    }
    required init?(coder: NSCoder) { fatalError("不用 nib") }

    func show(_ w: WorkRow, cover: NSImage?) {
        thumb.image = cover
        name.stringValue = w.name
        name.toolTip = w.name
        sub.stringValue = UIFormat.workSubtitle(w)
        setAccessibilityLabel("\(w.name)，\(sub.stringValue)")
    }
}

/// 选中行用中性灰（10 第 9.2 节 --accent-strong），不用系统的蓝色高亮。
final class DarkRowView: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        Theme.selected.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 4, dy: 2), xRadius: 6, yRadius: 6).fill()
    }
    override var isEmphasized: Bool { get { false } set {} }
}

extension NSLayoutConstraint {
    func with(priority: NSLayoutConstraint.Priority) -> NSLayoutConstraint {
        self.priority = priority
        return self
    }
}
