// 左栏「素材」：标题、「导入素材」、素材列表。一行一个素材卡（11 E14 的简化版）：名字中间省略，
// 第二行是种类、时长和大小，或者「找不到原文件」「原文件改过了」。空的时候一句话加一个按钮（11 S13）。
// 双击一行（或右键「加到时间线末尾」）把这个素材整段接到时间线上；右键「叠在画面上」从播放头处盖在视频上面。都由
// 编辑页换成 insert_clip。
import AppKit
import Kernel

@MainActor
final class MediaPanel: FillView, NSTableViewDataSource, NSTableViewDelegate, NSMenuItemValidation {
    var onImport: (@MainActor () -> Void)?
    var onAppend: (@MainActor (Asset) -> Void)?
    var onOverlay: (@MainActor (Asset) -> Void)?
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private let empty = NSStackView()
    private let checking = Theme.label(UIText.mediaChecking, size: 12, color: Theme.muted)
    private var items: [(Asset, AssetStatus)] = []
    private var importButtons: [NSButton] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        color = Theme.panel
        translatesAutoresizingMaskIntoConstraints = false

        let title = Theme.label(UIText.media, size: 13, weight: .semibold)
        let add = Theme.iconButton("plus", label: UIText.importMedia, target: self, action: #selector(runImport))
        let emptyImport = Theme.button(UIText.importMedia, target: self, action: #selector(runImport))
        importButtons = [add, emptyImport]
        let column = NSTableColumn(identifier: .init("media"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = 44
        table.backgroundColor = Theme.panel
        table.style = .plain
        table.dataSource = self
        table.delegate = self
        table.setAccessibilityLabel(UIText.media)
        table.target = self
        table.doubleAction = #selector(appendClicked)
        let menu = NSMenu()
        menu.addItem(withTitle: UIText.appendToTimeline, action: #selector(appendClicked), keyEquivalent: "").target = self
        menu.addItem(withTitle: UIText.overlayAtPlayhead, action: #selector(overlayClicked), keyEquivalent: "").target = self
        table.menu = menu
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false

        empty.orientation = .vertical
        empty.spacing = 10
        empty.addArrangedSubview(Theme.label(UIText.noMedia, color: Theme.muted))
        empty.addArrangedSubview(emptyImport)

        for v in [title, add, scroll, empty, checking] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            title.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            add.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            add.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            scroll.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            empty.centerXAnchor.constraint(equalTo: centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: centerYAnchor),
            checking.centerXAnchor.constraint(equalTo: centerXAnchor),
            checking.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        showChecking()
    }
    required init?(coder: NSCoder) { fatalError("不用 nib") }

    /// 素材清单还没核对完。超过 1 秒才显示「正在核对…」，免得闪（11 S14）。
    func showChecking() {
        empty.isHidden = true
        checking.isHidden = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.items.isEmpty, self.empty.isHidden else { return }
            self.checking.isHidden = false
        }
    }

    /// 媒体探测没接上时导入不可用，悬停说明原因（11 1.1）。
    func setImportEnabled(_ on: Bool) {
        for b in importButtons {
            b.isEnabled = on
            b.toolTip = on ? UIText.importMedia : UIText.importUnavailable
        }
    }

    func show(_ items: [(Asset, AssetStatus)]) {
        self.items = items
        checking.isHidden = true
        empty.isHidden = !items.isEmpty
        scroll.isHidden = items.isEmpty
        table.reloadData()
    }

    @objc private func runImport() { onImport?() }

    /// 双击的、或右键点的那一行。
    private var clicked: Int { table.clickedRow >= 0 ? table.clickedRow : table.selectedRow }

    @objc private func appendClicked() { appendItem(at: clicked) }

    @objc private func overlayClicked() {
        guard items.indices.contains(clicked) else { return }
        onOverlay?(items[clicked].0)
    }

    /// 「叠在画面上」只给有画面的素材用。
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard item.action == #selector(overlayClicked) else { return true }
        return items.indices.contains(clicked) && items[clicked].0.hasPicture
    }

    /// 把第 `row` 个素材接到时间线末尾（测试钩子也走这里，等于双击那一行）。
    func appendItem(at row: Int) {
        guard items.indices.contains(row) else { return }
        onAppend?(items[row].0)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = (tableView.makeView(withIdentifier: MediaCell.id, owner: nil) as? MediaCell) ?? MediaCell()
        cell.show(items[row].0, items[row].1)
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { DarkRowView() }
}

final class MediaCell: NSTableCellView {
    static let id = NSUserInterfaceItemIdentifier("MediaCell")
    private let name = Theme.label("", size: 13)
    private let sub = Theme.label("", size: 12, color: Theme.muted)

    init() {
        super.init(frame: .zero)
        identifier = Self.id
        addSubview(name)
        addSubview(sub)
        NSLayoutConstraint.activate([
            name.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            name.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),
            name.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            sub.leadingAnchor.constraint(equalTo: name.leadingAnchor),
            sub.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),
            sub.topAnchor.constraint(equalTo: name.bottomAnchor, constant: 2),
        ])
    }
    required init?(coder: NSCoder) { fatalError("不用 nib") }

    /// 找不回、换了的：行里写一句短的，悬停提示写内核给的原因（`AssetStatus.explanation`），不另编说法。
    func show(_ r: Asset, _ status: AssetStatus) {
        let fileName = (r.path as NSString).lastPathComponent
        name.stringValue = UIFormat.middleTruncate(fileName, limit: 24)
        let seconds = Double(r.media.duration) / Double(TimeBase.perSecond)
        let info = "\(MediaKind(path: fileName).label) · \(UIFormat.duration(seconds)) · \(UIFormat.bytes(r.size))"
        switch status {
        case .available:
            sub.stringValue = info
            sub.textColor = Theme.muted
            toolTip = r.path
        case .moved(let p):
            sub.stringValue = "\(info) · \(UIText.mediaMoved)"
            sub.textColor = Theme.muted
            toolTip = p
        case .changed(let p, let why):
            sub.stringValue = UIText.mediaChanged
            sub.textColor = Theme.warning
            toolTip = "\(p)\n\(why)"
        case .missing(let why):
            sub.stringValue = UIText.mediaMissing
            sub.textColor = Theme.warning
            toolTip = "\(r.path)\n\(why)"
        }
        let detail = status.explanation.map { "，\($0)" } ?? ""
        setAccessibilityLabel("\(fileName)，\(sub.stringValue)\(detail)")
    }
}
