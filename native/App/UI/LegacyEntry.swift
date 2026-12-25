// 导入旧作品的入口：作品列表页顶栏的「导入旧作品…」，有旧库才出现（进列表页时查一次，AppModel.hasLegacyData）。
// 点了先查旧版在不在跑：真的进程表从 NSWorkspace 取（各个 NSRunningApplication 的 bundle id），认表的逻辑在
// LegacyApp；开着就提示先退出。没开就弹一张表单跑导入（AppModel.importLegacy）：转圈，写着正在导第几个、一共
// 几个、哪个作品，导完一个就列出它的结果（导成了哪个作品、损失清单、补充说明，可以选中复制），能停下（停下时
// 已经列出来的留着）。跑完最上面一句总数。
// 只放在作品列表页：编辑页开着的作品碰不到导入续跑；表单盖住窗口，导入时也开不了作品。
import AppKit

extension LegacyApp {
    /// 现在的进程表里旧版开着时的提示，没开为 nil。
    @MainActor static func hintNow() -> String? {
        hint(NSWorkspace.shared.runningApplications.map(\.bundleIdentifier))
    }
}

/// 导入旧作品的表单。
@MainActor
final class LegacyImportSheet: NSViewController {
    /// 跑的时候点了「停下」。
    var onStop: (@MainActor () -> Void)?
    private let spinner = NSProgressIndicator()
    private let status = Theme.label(UIText.legacyImporting, size: 13)
    private let scroll = NSTextView.scrollableTextView()
    private var button: NSButton!
    private var running = true

    override func loadView() {
        let root = Theme.fill(Theme.panel)
        root.frame = NSRect(x: 0, y: 0, width: 560, height: 420)
        let title = Theme.label(UIText.legacyTitle, size: 15, weight: .semibold)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.startAnimation(nil)
        status.lineBreakMode = .byWordWrapping
        status.maximumNumberOfLines = 3
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let head = NSStackView(views: [spinner, status])
        head.spacing = 8
        if let text = scroll.documentView as? NSTextView {
            text.isEditable = false
            text.drawsBackground = false
            text.textContainerInset = NSSize(width: 4, height: 6)
        }
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        button = Theme.button(UIText.legacyStop, target: self, action: #selector(buttonClicked(_:)))
        button.keyEquivalent = "\u{1b}"
        for v in [title, head, scroll, button] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
        }
        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: root.topAnchor, constant: 20),
            title.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            head.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 12),
            head.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            head.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -20),
            scroll.topAnchor.constraint(equalTo: head.bottomAnchor, constant: 12),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            scroll.bottomAnchor.constraint(equalTo: button.topAnchor, constant: -12),
            button.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            button.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
        ])
        view = root
    }

    /// 内核报了一次进度。
    func step(_ s: LegacyStep) {
        guard running else { return }
        switch s {
        case .status(let text): status.stringValue = text
        case .finished(let row): append(row)
        }
    }

    /// 导入跑完（成了、停下了、出错了）。停下、出错时，已经列出来的结果留着。
    func finish(_ result: Result<LegacyReport, Error>) {
        running = false
        spinner.stopAnimation(nil)
        spinner.isHidden = true
        button.title = UIText.legacyDone
        button.isEnabled = true
        button.keyEquivalent = "\r"
        switch result {
        case .success(let report):
            status.stringValue = report.summary
            text?.textStorage?.setAttributedString(NSAttributedString())
            report.rows.forEach(append)
        case .failure(let error) where error is CancellationError:
            status.stringValue = UIText.legacyStopped
        case .failure(let error):
            status.stringValue = UIText.legacyFailed("\(error)")
            status.textColor = Theme.destructive
        }
    }

    private var text: NSTextView? { scroll.documentView as? NSTextView }

    /// 一个作品一段：旧作品、导得怎么样（没导成的红字）、损失清单和补充说明（灰字，一条一行）。接在后面。
    private func append(_ r: LegacyRow) {
        let out = NSMutableAttributedString()
        func add(_ s: String, _ font: NSFont, _ color: NSColor) {
            out.append(NSAttributedString(string: s + "\n", attributes: [.font: font, .foregroundColor: color]))
        }
        add(r.title, Theme.font(13, .medium), Theme.foreground)
        add(r.result, Theme.font(12), r.failed ? Theme.destructive : Theme.foreground)
        for d in r.details { add("· " + d, Theme.font(12), Theme.muted) }
        add("", Theme.font(6), Theme.muted)
        text?.textStorage?.append(out)
        text?.scrollToEndOfDocument(nil)
    }

    @objc private func buttonClicked(_ sender: Any?) {
        guard running else { return dismiss(nil) }
        button.isEnabled = false
        onStop?()
    }
}
