// 横幅（11 S11）：出现在区域顶部，不自动消失；写清发生了什么、内容有没有受影响、下一步；
// 最多一个主要操作加「关闭」。同一件事只显示一次：再次 show 同样的文字不叠加。
import AppKit

final class Banner: FillView {
    enum Tone { case info, error }

    private let text = Theme.label("", size: 13)
    private let action = Theme.button("", target: nil, action: nil)
    private let closeButton = Theme.iconButton("xmark", label: UIText.close, target: nil, action: nil)
    private var handler: (() -> Void)?
    private var height: NSLayoutConstraint!
    private(set) var message: String?

    override init(frame: NSRect) {
        super.init(frame: frame)
        color = Theme.card
        translatesAutoresizingMaskIntoConstraints = false
        text.lineBreakMode = .byWordWrapping
        text.maximumNumberOfLines = 2
        text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        action.target = self
        action.action = #selector(runAction)
        closeButton.target = self
        closeButton.action = #selector(dismiss)
        for v in [text, action, closeButton] { addSubview(v) }
        height = heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            height,
            text.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            text.centerYAnchor.constraint(equalTo: centerYAnchor),
            action.leadingAnchor.constraint(greaterThanOrEqualTo: text.trailingAnchor, constant: 12),
            action.centerYAnchor.constraint(equalTo: centerYAnchor),
            closeButton.leadingAnchor.constraint(equalTo: action.trailingAnchor, constant: 8),
            closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            closeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        isHidden = true
        setAccessibilityRole(.group)
    }
    required init?(coder: NSCoder) { fatalError("不用 nib") }

    /// 显示一条。`actionTitle` 为空就只有「关闭」。
    func show(_ message: String, tone: Tone = .info, actionTitle: String? = nil, handler: (() -> Void)? = nil) {
        self.message = message
        text.stringValue = message
        text.textColor = tone == .error ? Theme.destructive : Theme.foreground
        action.title = actionTitle ?? ""
        action.isHidden = actionTitle == nil
        self.handler = handler
        height.constant = 52
        isHidden = false
        setAccessibilityLabel(message)
        NSAccessibility.post(element: self, notification: .layoutChanged)
    }

    @objc func dismiss() {
        message = nil
        handler = nil
        height.constant = 0
        isHidden = true
    }

    @objc private func runAction() { handler?() }
}

/// 系统设置里「隐私与安全性 › 文件与文件夹」，用户在这里管外接盘的访问授权。
@MainActor func openPrivacySettings() {
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders") {
        NSWorkspace.shared.open(url)
    }
}
