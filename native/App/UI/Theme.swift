// 视觉：10 交互规范第 9 节的深色中性灰、字号、圆角，按 AppKit 做成几个小工厂函数。
import AppKit

@MainActor
enum Theme {
    static func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }

    static let background = rgb(0x0D0D0D)      // 应用背景、预览四周
    static let panel = rgb(0x161616)           // 面板
    static let card = rgb(0x1F1F1F)            // 抬高的面
    static let hover = rgb(0x262626)
    static let selected = rgb(0x2E2E2E)        // 选中行
    static let border = rgb(0x2A2A2A)
    static let foreground = rgb(0xE8E8E8)
    static let muted = rgb(0xA8A8A8)
    static let subtle = rgb(0x7A7A7A)
    static let primary = rgb(0x2563EB)
    static let warning = rgb(0xF59E0B)
    static let proposal = rgb(0x8B5CF6)        // Agent 的建议（审阅条、建议标记），紫色
    static let destructive = rgb(0xEF4444)

    static let topBarHeight: CGFloat = 44
    /// 顶栏左边给红绿灯按钮留的宽度。
    static let trafficLightInset: CGFloat = 78

    static func font(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont {
        .systemFont(ofSize: size, weight: weight)
    }

    static func label(_ text: String, size: CGFloat = 13, weight: NSFont.Weight = .regular,
                      color: NSColor = foreground) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.font = font(size, weight)
        l.textColor = color
        l.lineBreakMode = .byTruncatingTail
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }

    /// 主按钮（蓝底白字），一页只有一个。
    static func primaryButton(_ title: String, target: AnyObject?, action: Selector?) -> NSButton {
        let b = NSButton(title: title, target: target, action: action)
        b.bezelStyle = .push
        b.bezelColor = primary
        b.keyEquivalent = ""
        b.font = font(13, .medium)
        b.translatesAutoresizingMaskIntoConstraints = false
        return b
    }

    static func button(_ title: String, target: AnyObject?, action: Selector?) -> NSButton {
        let b = NSButton(title: title, target: target, action: action)
        b.bezelStyle = .push
        b.font = font(13)
        b.translatesAutoresizingMaskIntoConstraints = false
        return b
    }

    /// 只有图标的按钮：必须有提示文字和读屏文字（10 第 9.5 节）。
    static func iconButton(_ symbol: String, label: String, target: AnyObject?, action: Selector?) -> NSButton {
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: label) ?? NSImage()
        let b = NSButton(image: image, target: target, action: action)
        b.bezelStyle = .accessoryBarAction
        b.isBordered = false
        b.contentTintColor = muted
        b.toolTip = label
        b.setAccessibilityLabel(label)
        b.translatesAutoresizingMaskIntoConstraints = false
        return b
    }

    /// 纯色背景的视图。
    static func fill(_ color: NSColor) -> NSView {
        let v = FillView()
        v.color = color
        v.translatesAutoresizingMaskIntoConstraints = false
        return v
    }

    /// 1 像素分隔线。
    static func separator() -> NSView { fill(border) }
}

class FillView: NSView {
    var color: NSColor = Theme.panel { didSet { needsDisplay = true } }
    override var isOpaque: Bool { color.alphaComponent >= 1 }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { layer?.backgroundColor = color.cgColor }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError("不用 nib") }
}

/// 顶栏：高 44，空白处能拖动窗口（窗口用了全尺寸内容区，这里接管标题栏）。
final class TopBar: FillView {
    override var mouseDownCanMoveWindow: Bool { true }
    override init(frame: NSRect) {
        super.init(frame: frame)
        color = Theme.panel
        translatesAutoresizingMaskIntoConstraints = false
    }
    required init?(coder: NSCoder) { fatalError("不用 nib") }
}

extension NSView {
    func pin(_ v: NSView, top: CGFloat? = 0, leading: CGFloat? = 0, trailing: CGFloat? = 0, bottom: CGFloat? = 0) {
        v.translatesAutoresizingMaskIntoConstraints = false
        if v.superview !== self { addSubview(v) }
        var cs: [NSLayoutConstraint] = []
        if let top { cs.append(v.topAnchor.constraint(equalTo: topAnchor, constant: top)) }
        if let leading { cs.append(v.leadingAnchor.constraint(equalTo: leadingAnchor, constant: leading)) }
        if let trailing { cs.append(v.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -trailing)) }
        if let bottom { cs.append(v.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -bottom)) }
        NSLayoutConstraint.activate(cs)
    }
}
