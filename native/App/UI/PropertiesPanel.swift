// 属性栏（10 第 4.7 节：选中什么显示什么）。选中片段：素材名、入点、出点、时长、在时间线上的位置；标题片段
// 显示文字，可以改：回车或离开输入框时发一个改字意图（edit_text），一次改动一步撤销。下面是画面（位置、缩放、
// 旋转、不透明度）和音量，见 EffectControls。没选中：作品的时长和片段数。只发意图，不改作品，由编辑页换成
// 命令（不变量第 4 条）。正在改字时不重画，免得打到一半被冲掉。放不下时竖着滚。
import AppKit
import Kernel

@MainActor
final class PropertiesPanel: FillView {
    private let heading = Theme.label(UIText.properties, size: 13, weight: .semibold)
    private let rows = NSStackView()
    private let note = Theme.label("", size: 12, color: Theme.subtle)
    let effects = EffectSection()
    private var playhead: Ticks = 0
    /// 标题片段的文字框；正在改的那个片段。
    private var textField: NSTextField?
    private var editing: (clip: String, original: String)?
    private var shown: (clip: PlacedClip?, duration: Ticks, clips: Int, frame: Ticks)?

    /// 改字、改画面和音量：编辑页换成命令。
    var onIntent: (@MainActor (TimelineIntent) -> Void)? {
        didSet { effects.onIntent = onIntent }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        color = Theme.panel
        translatesAutoresizingMaskIntoConstraints = false
        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = 8
        note.maximumNumberOfLines = 0
        note.lineBreakMode = .byWordWrapping
        note.preferredMaxLayoutWidth = 240
        let stack = NSStackView(views: [heading, rows, effects, note])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let content = TopDown()
        content.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        scroll.documentView = content
        pin(scroll)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            content.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            content.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -16),
            effects.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            content.bottomAnchor.constraint(equalTo: stack.bottomAnchor, constant: 16),
        ])
        setAccessibilityLabel(UIText.properties)
        show(nil, duration: 0, clips: 0, frame: TimelineSlice.defaultFrame)
    }
    required init?(coder: NSCoder) { fatalError("不用 nib") }

    /// 选中了 `clip` 就显示它；nil 时显示作品概况。
    /// `frame` 是界面的一帧（画布的帧长），作品时长的时间码按它。
    func show(_ clip: PlacedClip?, duration: Ticks, clips: Int, frame: Ticks) {
        effects.show(clip?.item, playhead: playhead)
        if let shown, shown.clip == clip, shown.duration == duration, shown.clips == clips, shown.frame == frame {
            return
        }
        if let textField, textField.currentEditor() != nil, clip?.item.clip.id == editing?.clip { return }
        shown = (clip, duration, clips, frame)
        for v in rows.arrangedSubviews { v.removeFromSuperview() }
        textField = nil
        editing = nil
        guard let clip else {
            heading.stringValue = UIText.propWork
            add(UIText.propDuration, value(Timecode.string(duration, frame: frame)))
            add(UIText.propClips, value(UIText.clipCount(clips)))
            note.stringValue = UIText.propNothing
            note.isHidden = false
            return
        }
        let c = clip.item.clip
        let f = clip.item.frame
        heading.stringValue = UIText.properties
        note.isHidden = true
        if let title = c.title {
            let field = NSTextField(string: title.text)
            field.font = Theme.font(12)
            field.target = self
            field.action = #selector(textCommitted(_:))
            field.cell?.sendsActionOnEndEditing = true
            field.setAccessibilityLabel(UIText.propText)
            field.translatesAutoresizingMaskIntoConstraints = false
            field.widthAnchor.constraint(equalToConstant: 200).isActive = true
            textField = field
            editing = (c.id, title.text)
            add(UIText.propText, field)
        } else {
            add(UIText.propMedia, value(UIFormat.middleTruncate(clip.item.name, limit: 28), tip: clip.item.name))
            add(UIText.propIn, value(Timecode.string(c.sourceIn, frame: f)))
            add(UIText.propOut, value(Timecode.string(c.sourceOut, frame: f)))
        }
        add(UIText.propDuration, value(Timecode.string(c.duration, frame: f)))
        add(UIText.propStart, value(Timecode.string(c.start, frame: f)))
    }

    /// 上一个、下一个关键帧：编辑页挪播放头。
    var onSeek: (@MainActor (Ticks) -> Void)? {
        get { effects.onSeek }
        set { effects.onSeek = newValue }
    }

    /// 播放头动了：有关键帧的片段，画面和音量显示这一刻的值。
    func setPlayhead(_ t: Ticks) {
        playhead = t
        effects.move(playhead: t)
    }

    /// 回车或离开输入框：文字改了、不是空的才发；空的退回原文。
    @objc private func textCommitted(_ sender: NSTextField) {
        guard let editing else { return }
        let text = sender.stringValue
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sender.stringValue = editing.original
            return
        }
        guard text != editing.original else { return }
        self.editing = (editing.clip, text)
        onIntent?(.editText(clip: editing.clip, text: text))
    }

    /// 测试钩子用：像用户在文字框里改了字再回车。选中的不是标题（没有文字框）返回 false。
    func enterText(_ text: String) -> Bool {
        guard let textField else { return false }
        textField.stringValue = text
        textCommitted(textField)
        return true
    }

    private func value(_ text: String, tip: String? = nil) -> NSTextField {
        let v = Theme.label(text, size: 12)
        if text.first?.isNumber == true { v.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular) }
        v.toolTip = tip
        v.lineBreakMode = .byTruncatingMiddle
        v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return v
    }

    private func add(_ name: String, _ v: NSView) {
        let key = Theme.label(name, size: 12, color: Theme.muted)
        key.widthAnchor.constraint(equalToConstant: 48).isActive = true
        let row = NSStackView(views: [key, v])
        row.spacing = 8
        rows.addArrangedSubview(row)
    }
}

/// 从上往下排的滚动内容。
private final class TopDown: NSView {
    override var isFlipped: Bool { true }
}
