import Agent
import AppKit
import Kernel

@MainActor
final class ThreeVersionsPane: FillView {
    private let model: ThreeVersions
    private let row = NSStackView()
    private let message = Theme.label("", size: 12, color: Theme.warning)
    private let adopt = NSButton(title: "采用所选版", target: nil, action: nil)
    private let original = NSButton(title: "看原版", target: nil, action: nil)
    private let discard = NSButton(title: "丢掉本轮", target: nil, action: nil)
    private let play = NSButton(title: "播放 / 暂停", target: nil, action: nil)
    private var showingOriginal = false
    var onPreview: ((Int64?, Ticks?) -> Void)?
    var onDecision: ((Bool) -> Void)?
    var onPlay: (() -> Void)?

    init(_ model: ThreeVersions) {
        self.model = model
        super.init(frame: .zero)
        color = Theme.panel
        translatesAutoresizingMaskIntoConstraints = false
        row.distribution = .fillEqually
        for (button, action) in [(adopt, #selector(choose)), (original, #selector(toggleOriginal)),
                                 (discard, #selector(closeRound)), (play, #selector(togglePlayback))] {
            button.target = self
            button.action = action
            button.controlSize = .small
        }
        message.lineBreakMode = .byTruncatingTail
        let footer = NSStackView(views: [original, play, adopt, discard, message])
        let stack = NSStackView(views: [row, footer])
        stack.orientation = .vertical
        stack.alignment = .leading
        pin(stack, top: 6, leading: 10, trailing: 10, bottom: nil)
        row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }
    required init?(coder: NSCoder) { fatalError("不用 nib") }

    func render() {
        for view in row.arrangedSubviews {
            row.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        for (index, column) in model.columns.enumerated() {
            let intent = Team.intents[index]
            let button = NSButton(title: intent, target: self, action: #selector(selectVersion(_:)))
            button.tag = index
            button.setButtonType(.onOff)
            button.state = model.selected == index ? .on : .off
            button.isEnabled = column.reference != nil && !model.deciding
            let image = NSImageView(image: column.image.flatMap { NSImage(data: $0) } ?? NSImage())
            image.imageScaling = .scaleProportionallyUpOrDown
            image.heightAnchor.constraint(equalToConstant: 52).isActive = true
            let status = Theme.label(column.status, size: 12, color: Theme.muted)
            status.lineBreakMode = .byTruncatingTail
            if let error = column.frameError {
                status.stringValue += " · 缩略图不可用"
                status.toolTip = error
            } else {
                status.toolTip = column.status
            }
            let detail = column.summary.map {
                let duration = String(format: "%.2f 秒", Double($0.duration ?? 0) / Double(TimeBase.perSecond))
                return "\(duration)    增 \($0.added.count)  删 \($0.removed.count)  改 \($0.changed.count)"
                    + ($0.canvasChanged ? "  ·  画布已改" : "")
            } ?? "—"
            let card = NSStackView(views: [button, image, status, Theme.label(detail, size: 12, color: Theme.foreground)])
            card.orientation = .vertical
            card.spacing = 2
            row.addArrangedSubview(card)
        }
        adopt.isEnabled = model.canAdopt
        discard.isEnabled = model.canDiscard
        if model.selected == nil { showingOriginal = false }
        original.isEnabled = model.selected != nil && !model.deciding
        play.isEnabled = original.isEnabled
        original.title = showingOriginal ? "看所选版" : "看原版"
        message.stringValue = model.message
    }

    @objc private func selectVersion(_ sender: NSButton) {
        showingOriginal = false
        if let (draft, at) = model.preview(sender.tag) { onPreview?(draft, at) }
    }

    @objc private func toggleOriginal() {
        guard let index = model.selected else { return }
        showingOriginal.toggle()
        if let (draft, at) = model.preview(index) { onPreview?(showingOriginal ? nil : draft, at) }
    }
    @objc private func choose() { onDecision?(true) }
    @objc private func closeRound() { onDecision?(false) }
    @objc private func togglePlayback() { onPlay?() }
}
