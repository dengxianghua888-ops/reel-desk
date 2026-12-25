// 属性栏里的蒙版和模糊（K-13b）：形状菜单、数字框、反转勾选，不带滑块。数字框回车或离开时发一个意图，菜单、
// 勾选点了就发；一次一项、一条命令、一步撤销。正在填的数字框不跟着刷新。换算和落成哪条命令在 ShapeField。
// 纯音频的片段没有画面，整组不显示。
import AppKit
import Kernel

/// 一个数字框：显示存的值的十分之一（模糊强度照原样），回车或离开时报一次；填的不是数退回原值。
@MainActor
final class NumberBox: NSTextField {
    private let range: ClosedRange<Int>
    private let tenths: Bool
    private var current = 0
    var onCommit: (@MainActor (Int) -> Void)?

    init(range: ClosedRange<Int>, tenths: Bool, label: String) {
        self.range = range
        self.tenths = tenths
        super.init(frame: .zero)
        font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        alignment = .right
        target = self
        action = #selector(typed(_:))
        cell?.sendsActionOnEndEditing = true
        setAccessibilityLabel(label)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 54).isActive = true
    }
    required init?(coder: NSCoder) { fatalError("不用 nib") }

    /// 显示作品里的值；正在填时不动。
    func show(_ v: Int) {
        guard currentEditor() == nil else { return }
        current = v
        stringValue = text(v)
    }

    private func text(_ v: Int) -> String { tenths ? EffectField.text(v) : "\(v)" }

    @objc private func typed(_ f: NSTextField) {
        guard let v = EffectField.parse(stringValue, range: range, tenths: tenths) else {
            stringValue = text(current)
            return
        }
        stringValue = text(v)
        guard v != current else { return }
        current = v
        onCommit?(v)
    }

    /// 测试钩子用：像填了 `s` 再回车。
    func enter(_ s: String) {
        stringValue = s
        typed(self)
    }
}

/// 一个形状（蒙版，或模糊的范围）：第一行选形状，选了才显示位置、大小、旋转、羽化和反转。
@MainActor
final class ShapeGroup: NSStackView {
    private let picker = NSPopUpButton()
    private var boxes: [Mask.Field: NumberBox] = [:]
    private let invert: NSButton
    private let detail = NSStackView()
    var onEdit: (@MainActor (ShapeEdit) -> Void)?

    init(label: String, none: String, inverted: String) {
        invert = NSButton(checkboxWithTitle: inverted, target: nil, action: nil)
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 6
        picker.addItems(withTitles: [none, UIText.shapeRect, UIText.shapeEllipse])
        picker.controlSize = .small
        picker.target = self
        picker.action = #selector(picked(_:))
        picker.setAccessibilityLabel(label)
        invert.controlSize = .small
        invert.font = Theme.font(12)
        invert.target = self
        invert.action = #selector(flipped(_:))
        addArrangedSubview(Self.row(label, [picker]))
        detail.orientation = .vertical
        detail.alignment = .leading
        detail.spacing = 6
        let rows: [(String, [Mask.Field])] = [(UIText.shapePosition, [.x, .y]), (UIText.shapeSize, [.w, .h]),
                                              (UIText.propRotation, [.rotation]), (UIText.shapeFeather, [.feather])]
        for (name, parts) in rows {
            var views: [NSView] = []
            for p in parts {
                let box = NumberBox(range: Mask.range(of: p), tenths: true, label: "\(label) \(name)")
                box.onCommit = { [weak self] v in self?.onEdit?(.number(p, v)) }
                boxes[p] = box
                views += [box, Theme.label(ShapeField.unit(p), size: 12, color: Theme.muted)]
            }
            detail.addArrangedSubview(Self.row(name, views))
        }
        detail.addArrangedSubview(invert)
        addArrangedSubview(detail)
    }
    required init?(coder: NSCoder) { fatalError("不用 nib") }

    /// 名字（48 宽）加几个控件排一行。
    static func row(_ name: String, _ views: [NSView]) -> NSStackView {
        let key = Theme.label(name, size: 12, color: Theme.muted)
        key.widthAnchor.constraint(equalToConstant: 48).isActive = true
        let row = NSStackView(views: [key] + views)
        row.spacing = 6
        return row
    }

    /// 显示作品里的形状；nil 时只留第一行。
    func show(_ m: Mask?) {
        picker.selectItem(at: m.map { $0.shape == .rect ? 1 : 2 } ?? 0)
        detail.isHidden = m == nil
        guard let m else { return }
        for (p, box) in boxes { box.show(m[p]) }
        invert.state = m.inverted ? .on : .off
    }

    @objc private func picked(_ sender: NSPopUpButton) {
        onEdit?(.shape([nil, Mask.Shape.rect, .ellipse][max(0, sender.indexOfSelectedItem)]))
    }

    @objc private func flipped(_ sender: NSButton) { onEdit?(.inverted(sender.state == .on)) }

    /// 测试钩子用：像在菜单里选了 `shape`。
    func pick(_ shape: Mask.Shape?) {
        picker.selectItem(at: shape.map { $0 == .rect ? 1 : 2 } ?? 0)
        picked(picker)
    }
}

/// 蒙版一组、模糊一组。模糊强度是 0（没有模糊）时不显示范围。
@MainActor
final class ShapeSection: NSStackView {
    let mask = ShapeGroup(label: UIText.shapeKind, none: UIText.shapeNone, inverted: UIText.maskInverted)
    let blurAmount = NumberBox(range: ShapeField.blurRange, tenths: false, label: UIText.blurAmount)
    let region = ShapeGroup(label: UIText.blurRegion, none: UIText.shapeWhole, inverted: UIText.blurInverted)
    private var clip: SliceClip?
    var onIntent: (@MainActor (TimelineIntent) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        orientation = .vertical
        alignment = .leading
        spacing = 6
        translatesAutoresizingMaskIntoConstraints = false
        let maskHeading = Theme.label(UIText.effectMask, size: 12, weight: .semibold)
        maskHeading.toolTip = UIText.tipMask
        let blurHeading = Theme.label(UIText.effectBlur, size: 12, weight: .semibold)
        blurHeading.toolTip = UIText.tipBlur
        let amount = ShapeGroup.row(UIText.blurAmount, [blurAmount])
        amount.toolTip = UIText.tipBlur
        for v in [maskHeading, mask, blurHeading, amount, region] { addArrangedSubview(v) }
        setCustomSpacing(14, after: mask)
        mask.onEdit = { [weak self] e in self?.send { .editMask(clip: $0, edit: e) } }
        blurAmount.onCommit = { [weak self] v in self?.send { .setBlur(clip: $0, amount: v) } }
        region.onEdit = { [weak self] e in self?.send { .editBlurRegion(clip: $0, edit: e) } }
    }
    required init?(coder: NSCoder) { fatalError("不用 nib") }

    /// 显示 `clip` 的蒙版和模糊；没有画面的（纯音频）整组收起。
    func show(_ clip: SliceClip?) {
        self.clip = clip
        isHidden = clip?.hasPicture != true
        guard let c = clip?.clip, !isHidden else { return }
        mask.show(c.mask)
        blurAmount.show(c.blur?.amount ?? 0)
        region.isHidden = c.blur == nil
        region.show(c.blur?.region)
    }

    /// 一条命令没做成（或丢了）：按作品里的值重新显示。
    func revert() { show(clip) }

    private func send(_ make: (String) -> TimelineIntent) {
        guard let id = clip?.clip.id else { return }
        onIntent?(make(id))
    }
}
