import Agent
import AppKit

extension EditorViewController {
    func showStyleCards() {
        guard let clipID = timeline.canvas.selection else {
            return banner.show("请先选中一段有声视频")
        }
        Task { @MainActor in
            do {
                let library = StyleCardLibrary(directory: model.directory)
                let cards = try await model.libraryGate.value { try library.read() }.get()
                guard let first = cards.first else { return banner.show("作品库没有启用的风格卡") }
                await queue.drain()
                let state = await engine.currentState()
                if !cards.contains(where: { (try? StyleCardTrial.check($0, clipID: clipID, document: state.document)) != nil }) {
                    try StyleCardTrial.check(first, clipID: clipID, document: state.document)
                }
                guard timeline.canvas.selection == clipID, let window = view.window, window.attachedSheet == nil else { return }
                styleCardSheet(cards, clipID: clipID, basis: state.basis, window: window)
            } catch {
                banner.show(error.localizedDescription, tone: .error)
            }
        }
    }

    private func styleCardSheet(_ cards: [StyleCardV1], clipID: String, basis: String, window: NSWindow) {
        let key = UUID()
        let alert = NSAlert()
        alert.messageText = "风格卡"
        let picker = NSPopUpButton(frame: .zero, pullsDown: false)
        picker.setAccessibilityLabel("风格卡")
        let byName = Dictionary(grouping: cards, by: \.name)
        picker.addItems(withTitles: cards.map(\.id))
        for (index, card) in cards.enumerated() {
            picker.item(at: index)?.title = byName[card.name]?.count == 1 ? card.name : "\(card.name)〔\(card.id)〕"
        }
        picker.selectItem(at: 0)
        let title = NSTextField(string: "")
        title.placeholderString = "标题文字"
        title.setAccessibilityLabel("标题文字")
        let fields = NSStackView(views: [picker, title])
        fields.orientation = .vertical
        fields.alignment = .leading
        fields.frame.size.width = 260
        title.widthAnchor.constraint(equalToConstant: 260).isActive = true
        picker.widthAnchor.constraint(equalTo: title.widthAnchor).isActive = true
        fields.frame.size.height = fields.fittingSize.height
        alert.accessoryView = fields
        alert.addButton(withTitle: "试做")
        alert.addButton(withTitle: UIText.cancel)
        alert.window.initialFirstResponder = title
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, cards.indices.contains(picker.indexOfSelectedItem),
                  let self else { return }
            let trial = StyleCardTrial(card: cards[picker.indexOfSelectedItem], clipID: clipID,
                                       title: title.stringValue, basis: basis, key: key)
            Task { @MainActor in
                let outcome = await self.queue.enqueueStyleTrial(trial)
                guard self.view.window != nil else { return }
                switch outcome {
                case .done: self.banner.show("已生成建议")
                case .failed(let why), .dropped(let why), .partly(let why): self.banner.show(why, tone: .error)
                }
            }
        }
    }
}
