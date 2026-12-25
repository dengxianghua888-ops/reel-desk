// 属性栏里的画面、音量控件（K-13a）：每项一个滑块、一个数字框和一个 ◆。拖滑块时只变数字，松手才发一个意图；
// 数字框回车或离开时发。一个手势一条命令、一步撤销（set_transform、set_volume，有关键帧时 set_keyframe）。
// ◆ 在播放头这一帧打或删关键帧，右键选过渡方式；上面一行是上一个、下一个关键帧。
// 正在拖或正在填的那一项不跟着刷新，免得打到一半被冲掉。数值的换算在 EffectField。
import AppKit
import Kernel

/// 松手才算完的滑块。控件按下后有两种跟法：老的在 `mouseDown` 里跟踪到松手才返回（松手那一下被跟踪循环
/// 吃掉，不再走 `mouseUp`）；新的立刻返回，松手另走 `mouseUp`。两条路都接上，松手只报一次。窗口不在前台时
/// 第一下就能拖（和时间线一样）。
private final class ReleaseSlider: NSSlider {
    private(set) var tracking = false
    var onRelease: (() -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with e: NSEvent) {
        tracking = true
        super.mouseDown(with: e)
        if NSApp.currentEvent?.type == .leftMouseUp || NSEvent.pressedMouseButtons & 1 == 0 { finish() }
    }

    override func mouseUp(with e: NSEvent) {
        super.mouseUp(with: e)
        finish()
    }

    func finish() {
        guard tracking else { return }
        tracking = false
        onRelease?()
    }

    /// 测试钩子用：像按住了（真鼠标按住时 `mouseDown` 才会进跟踪）。
    func press() { tracking = true }
}

@MainActor
final class EffectRow: NSStackView {
    let property: ClipProperty
    private let key: NSTextField
    private let slider = ReleaseSlider()
    private let field = NSTextField(string: "")
    private let diamond = NSButton()
    private let curves = NSMenu()
    /// 作品里现在的值（数字框填坏了退回它；和它一样的不发）。
    private var current = 0
    /// 改了一项。发出去返回 nil；发不了（有关键帧、播放头已经离开片段）返回这一刻的读数，控件按它退回。
    var onCommit: (@MainActor (ClipProperty, Int) -> EffectField.Reading?)?
    /// 点了 ◆；右键选了过渡方式。
    var onKey: (@MainActor (ClipProperty) -> Void)?
    var onCurve: (@MainActor (ClipProperty, KeyframeCurve) -> Void)?

    init(_ p: ClipProperty) {
        property = p
        key = Theme.label(EffectField.name(p), size: 12, color: Theme.muted)
        super.init(frame: .zero)
        let range = EffectField.sliderRange(p)
        slider.minValue = Double(range.lowerBound)
        slider.maxValue = Double(range.upperBound)
        slider.isContinuous = true
        slider.controlSize = .small
        slider.target = self
        slider.action = #selector(slid(_:))
        slider.onRelease = { [weak self] in self?.released() }
        slider.setAccessibilityLabel(EffectField.name(p))
        field.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        field.alignment = .right
        field.target = self
        field.action = #selector(typed(_:))
        field.cell?.sendsActionOnEndEditing = true
        field.setAccessibilityLabel(EffectField.name(p))
        let unit = Theme.label(EffectField.unit(p), size: 12, color: Theme.muted)
        diamond.isBordered = false
        diamond.imagePosition = .imageOnly
        diamond.target = self
        diamond.action = #selector(toggled(_:))
        curves.autoenablesItems = false
        for (title, curve) in [(UIText.curveLinear, KeyframeCurve.linear), (UIText.curveHold, .hold),
                               (UIText.curveEase, .ease)] {
            let item = NSMenuItem(title: title, action: #selector(curvePicked(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = curve.rawValue
            curves.addItem(item)
        }
        diamond.menu = curves
        for v in [key, slider, field, unit, diamond] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addArrangedSubview(v)
        }
        spacing = 8
        setCustomSpacing(4, after: field)
        NSLayoutConstraint.activate([
            key.widthAnchor.constraint(equalToConstant: 48),
            field.widthAnchor.constraint(equalToConstant: 54),
            unit.widthAnchor.constraint(equalToConstant: 12),
            diamond.widthAnchor.constraint(equalToConstant: 16),
            slider.widthAnchor.constraint(greaterThanOrEqualToConstant: 70),
        ])
        toolTip = EffectField.tip(p)
    }
    required init?(coder: NSCoder) { fatalError("不用 nib") }

    /// 正在拖滑块或正在填数字。
    var busy: Bool { slider.tracking || field.currentEditor() != nil }

    /// 显示作品里的值；正在拖或正在填时不动。
    func show(_ r: EffectField.Reading) {
        guard !busy else { return }
        current = r.value
        field.stringValue = EffectField.text(r.value)
        slider.doubleValue = Double(r.value)
        slider.isEnabled = r.editable
        field.isEnabled = r.editable
        key.textColor = r.keyed ? Theme.warning : Theme.muted
        toolTip = r.keyed ? (r.editable ? UIText.keyedHere : UIText.keyedOutside) : EffectField.tip(property)
        let on = r.key != nil
        let tip = !r.inside ? UIText.keyOutside : on ? UIText.keyRemove : UIText.keyAdd
        diamond.image = NSImage(systemSymbolName: on ? "diamond.fill" : "diamond", accessibilityDescription: tip)
        diamond.contentTintColor = on ? Theme.warning : Theme.muted
        diamond.isEnabled = r.inside
        diamond.toolTip = tip
        diamond.setAccessibilityLabel("\(EffectField.name(property)) \(tip)")
        for item in curves.items {
            item.isEnabled = on
            item.state = item.representedObject as? String == r.key?.rawValue ? .on : .off
        }
    }

    @objc private func toggled(_ sender: NSButton) { onKey?(property) }

    @objc private func curvePicked(_ item: NSMenuItem) {
        guard let raw = item.representedObject as? String, let curve = KeyframeCurve(rawValue: raw) else { return }
        onCurve?(property, curve)
    }

    /// 拖着时只变数字；键盘、辅助功能这些一下就完的改动直接发。
    @objc private func slid(_ s: NSSlider) {
        let v = Int(s.doubleValue.rounded())
        field.stringValue = EffectField.text(v)
        if !slider.tracking { commit(v) }
    }

    private func released() { commit(Int(slider.doubleValue.rounded())) }

    /// 回车或离开数字框：不是数就退回原值；超出范围的夹到范围里。
    @objc private func typed(_ f: NSTextField) {
        guard let v = EffectField.parse(f.stringValue, property) else {
            f.stringValue = EffectField.text(current)
            return
        }
        f.stringValue = EffectField.text(v)
        slider.doubleValue = Double(v)
        commit(v)
    }

    private func commit(_ v: Int) {
        guard v != current else { return }
        if let now = onCommit?(property, v) {
            field.abortEditing()
            show(now)
            return
        }
        current = v
    }

    /// 测试钩子用：像点了 ◆（灰着时不算）。
    func clickDiamond() -> Bool {
        guard diamond.isEnabled else { return false }
        toggled(diamond)
        return true
    }

    /// 测试钩子用：像在数字框里填了 `text` 再回车。
    func enter(_ text: String) {
        field.stringValue = text
        typed(field)
    }

    /// 测试钩子用：像按住滑块拖过 `values`、在最后一个松手。拖的过程和真拖一样走滑块的动作（只变数字），
    /// 松手走 `finish`（发一条）。返回拖到一半时数字框显示的字。合成的鼠标事件进不了滑块的跟踪（它看真鼠标键
    /// 有没有按着），所以不经事件。
    func drag(through values: [Int]) -> String {
        slider.press()
        var midway = ""
        for (i, v) in values.enumerated() {
            slider.doubleValue = Double(v)
            slid(slider)
            if i == values.count / 2 { midway = field.stringValue }
        }
        slider.finish()
        return midway
    }
}

/// 关键帧的上一个、下一个，画面一组、声音一组，下面是蒙版和模糊（ShapeSection）。选中片段换了、片段变了都调
/// `show`；播放头动了调 `move`（值跟着关键帧变，◆ 跟着这一帧变）。没有画面的片段（纯音频）不显示画面这一组。
@MainActor
final class EffectSection: NSStackView {
    private let pictureHeading = Theme.label(UIText.effectPicture, size: 12, weight: .semibold)
    private let soundHeading = Theme.label(UIText.effectSound, size: 12, weight: .semibold)
    private let prev = Theme.iconButton("chevron.left", label: UIText.keyPrev, target: nil, action: nil)
    private let next = Theme.iconButton("chevron.right", label: UIText.keyNext, target: nil, action: nil)
    private var jumps: (prev: Ticks?, next: Ticks?) = (nil, nil)
    private(set) var rows: [ClipProperty: EffectRow] = [:]
    let shapes = ShapeSection()
    private var clip: SliceClip?
    private var playhead: Ticks = 0

    /// 改了一项：编辑页换成命令。
    var onIntent: (@MainActor (TimelineIntent) -> Void)? {
        didSet { shapes.onIntent = onIntent }
    }
    /// 上一个、下一个关键帧：编辑页挪播放头（预览和时间线跟着）。
    var onSeek: (@MainActor (Ticks) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        orientation = .vertical
        alignment = .leading
        spacing = 6
        translatesAutoresizingMaskIntoConstraints = false
        for (b, action) in [(prev, #selector(jumpPrev(_:))), (next, #selector(jumpNext(_:)))] {
            b.target = self
            b.action = action
            b.controlSize = .small
        }
        addArrangedSubview(ShapeGroup.row(UIText.keyframes, [prev, next]))
        addArrangedSubview(pictureHeading)
        for p in EffectField.picture { add(p) }
        setCustomSpacing(14, after: rows[.opacity]!)
        addArrangedSubview(soundHeading)
        add(.volume)
        setCustomSpacing(14, after: rows[.volume]!)
        addArrangedSubview(shapes)
    }
    required init?(coder: NSCoder) { fatalError("不用 nib") }

    private func add(_ p: ClipProperty) {
        let row = EffectRow(p)
        row.onCommit = { [weak self] p, v in self?.commit(p, v) }
        row.onKey = { [weak self] p in self?.send { EffectField.toggleKey($0, p, playhead: $1, frame: $2) } }
        row.onCurve = { [weak self] p, c in self?.send { EffectField.setCurve($0, p, c, playhead: $1, frame: $2) } }
        rows[p] = row
        addArrangedSubview(row)
        row.trailingAnchor.constraint(equalTo: trailingAnchor).isActive = true
    }

    /// 显示 `clip`（nil 时整组收起）。没有声音的片段（文字、没有音频的素材）不显示音量，没有画面的不显示画面。
    func show(_ clip: SliceClip?, playhead: Ticks) {
        self.clip = clip
        self.playhead = playhead
        isHidden = clip == nil
        shapes.show(clip)
        refresh()
    }

    /// 播放头动了：值（有关键帧时）、◆、上一个下一个跟着变；蒙版、模糊不变。
    func move(playhead: Ticks) {
        guard playhead != self.playhead else { return }
        self.playhead = playhead
        refresh()
    }

    /// 一条命令没做成（或丢了）：按作品里的值重新显示。
    func revert() {
        show(clip, playhead: playhead)
    }

    private func refresh() {
        guard let clip else { return }
        let audio = clip.hasAudio, picture = clip.hasPicture
        soundHeading.isHidden = !audio
        pictureHeading.isHidden = !picture
        for (p, row) in rows {
            row.isHidden = p == .volume ? !audio : !picture
            if !row.isHidden { row.show(EffectField.read(clip.clip, p, playhead: playhead, frame: clip.frame)) }
        }
        jumps = EffectField.neighbors(clip.clip, playhead: playhead, frame: clip.frame)
        prev.isEnabled = jumps.prev != nil
        next.isEnabled = jumps.next != nil
    }

    @objc private func jumpPrev(_ sender: Any?) { jumps.prev.map { onSeek?($0) } }
    @objc private func jumpNext(_ sender: Any?) { jumps.next.map { onSeek?($0) } }

    private func commit(_ p: ClipProperty, _ v: Int) -> EffectField.Reading? {
        guard let item = clip else { return nil }
        guard let intent = EffectField.intent(item.clip, p, v, playhead: playhead, frame: item.frame) else {
            return EffectField.read(item.clip, p, playhead: playhead, frame: item.frame)
        }
        onIntent?(intent)
        return nil
    }

    /// ◆、过渡方式：按这一刻的片段、播放头、帧长定意图；发不了（播放头不在片段上）就不发。
    private func send(_ make: (Clip, Ticks, Ticks) -> TimelineIntent?) {
        guard let item = clip, let intent = make(item.clip, playhead, item.frame) else { return }
        onIntent?(intent)
    }
}
