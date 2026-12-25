import AppKit
import Kernel
import UniformTypeIdentifiers

@MainActor
final class FCPXMLExportPanel: NSObject, NSOpenSavePanelDelegate {
    private var replacement: FCPXMLExport.Replacement?
    private var job: Task<FCPXMLLossList, Error>?
    private var stop: (() -> Bool)?
    private var isQuitting = false
    private(set) var isBusy = false

    func choose(engine: Engine, title: String, window: NSWindow, preselected: @escaping @MainActor (String) -> URL?) {
        guard !isBusy, window.attachedSheet == nil else { return }
        isBusy = true
        Task.immediate {
            defer { isBusy = false }
            let export = await FCPXMLExport.capture(engine)
            guard !isQuitting else { return }
            let stem = title.components(separatedBy: CharacterSet(charactersIn: "/:\\")).joined(separator: "-")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let filename = "\(stem.isEmpty || stem == "." || stem == ".." ? "剪辑时间线" : stem).fcpxml"
            if let url = preselected(filename) {
                await write(export, to: url, replacing: nil, window: window)
                return
            }
            let panel = NSSavePanel()
            if let kind = UTType(filenameExtension: "fcpxml") { panel.allowedContentTypes = [kind] }
            panel.nameFieldStringValue = filename
            panel.message = "素材用匿名占位，原片需要在对方软件里重新关联。"
            panel.prompt = UIText.export
            panel.canCreateDirectories = true
            panel.delegate = self
            replacement = nil
            let response = await panel.beginSheetModal(for: window)
            guard response == .OK, let url = panel.url else { return }
            let approved = replacement?.url == url.standardizedFileURL ? replacement : nil
            await write(export, to: url, replacing: approved, window: window)
        }
    }

    func panel(_ sender: Any, userEnteredFilename filename: String, confirmed: Bool) -> String? {
        if confirmed, let panel = sender as? NSSavePanel, let directory = panel.directoryURL {
            let name = (filename as NSString).pathExtension.lowercased() == "fcpxml" ? filename : filename + ".fcpxml"
            replacement = FCPXMLExport.Replacement(directory.appendingPathComponent(name))
        }
        return filename
    }

    private func write(_ export: FCPXMLExport, to url: URL, replacing: FCPXMLExport.Replacement?, window: NSWindow) async {
        let progress = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 240, height: 90),
                               styleMask: [.titled], backing: .buffered, defer: false)
        progress.title = "正在导出 FCPXML"
        let button = NSButton(title: "取消导出", target: self, action: #selector(cancel(_:)))
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.startAnimation(nil)
        let stack = NSStackView(views: [spinner, button])
        stack.distribution = .gravityAreas
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 20, bottom: 16, right: 20)
        progress.contentView = stack
        progress.isFloatingPanel = true
        progress.center()
        progress.orderFront(nil)

        let job = Task.detached { try await export.write(to: url, replacing: replacing) }
        self.job = job
        stop = {
            guard export.cancel() else { return false }
            job.cancel()
            return true
        }
        let result = await job.result
        self.job = nil
        stop = nil
        progress.orderOut(nil)
        guard !isQuitting else { return }
        switch result {
        case .success(let losses): show(losses, in: window)
        case .failure(is CancellationError): break
        case .failure(let error):
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "FCPXML 导出失败"
            alert.informativeText = "\(error)"
            alert.addButton(withTitle: UIText.close)
            alert.beginSheetModal(for: window) { _ in }
        }
    }

    @objc private func cancel(_ sender: NSButton) {
        if stop?() == true { sender.title = "正在取消…" }
        sender.isEnabled = false
    }

    func cancelBeforeQuit() -> Task<Void, Never>? {
        isQuitting = true
        guard let job else { return nil }
        _ = stop?()
        return Task.detached { _ = await job.result }
    }

    private func show(_ list: FCPXMLLossList, in window: NSWindow) {
        let text = list.text
        let scroll = NSTextView.scrollableTextView()
        scroll.frame = NSRect(x: 0, y: 0, width: 440, height: 200)
        if let view = scroll.documentView as? NSTextView {
            view.string = text
            view.isEditable = false
            view.font = .systemFont(ofSize: 13)
        }
        let alert = NSAlert()
        alert.messageText = "FCPXML 损失清单"
        alert.informativeText = "文件已导出。"
        alert.accessoryView = scroll
        alert.addButton(withTitle: UIText.close)
        alert.addButton(withTitle: "复制损失清单")
        alert.beginSheetModal(for: window) { response in
            guard response == .alertSecondButtonReturn else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
    }
}
