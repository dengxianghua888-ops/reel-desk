// 编辑器的素材栏和保存状态（从 EditorView 拆出来，行为不变）：读素材栏（核对完已经过时的清单不上屏）、从系统
// 打开面板导入（只碰用户选中的文件）、把保存状态（SaveStatus）画到顶栏、等外接盘授权的提示，以及导出的结果。
import AppKit
import Kernel
import UniformTypeIdentifiers

extension EditorViewController {
    // MARK: 导出

    /// 导完：成了给「在访达中显示」；没成的原因是导出自己说的（是素材、已存在、时间线是空的……）。
    func exportFinished(_ outcome: ExportControl.Outcome) {
        switch outcome {
        case .done(let url):
            banner.show(UIText.exportDone(url.lastPathComponent), actionTitle: UIText.revealInFinder) {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        case .failed(let why): banner.show(UIText.exportFailed(why), tone: .error)
        case .cancelled: banner.show(UIText.exportCancelled)
        }
    }

    func loadMedia() {
        mediaPanel.showChecking()
        model.media(of: engine, onSlow: { [weak self] in
            self?.showWaitingDisk()
        }, completion: { [weak self] result in
            guard let self else { return }
            self.clearWaitingDisk()
            switch result {
            case .success(let items):
                let table = Dictionary(items.map { ($0.0.id, $0.0) }, uniquingKeysWith: { a, _ in a })
                guard self.listing.finished(table) else { return } // 过时了：更新的那次核对在路上
                self.mediaPanel.show(items)
            case .failure(let e): self.banner.show(UIText.libraryFailed("\(e)"), tone: .error)
            }
        })
    }

    /// 素材栏右键「叠在画面上」：从播放头处起（和加文字同一个位置）。
    func overlay(_ asset: Asset) {
        timeline.send(.overlay(asset: asset.id, length: asset.media.duration, at: timeline.canvas.playhead))
    }

    var canImport: Bool { model.probe != nil }

    @objc func importMedia(_ sender: Any?) {
        guard canImport, let window = view.window else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.movie, .audio, .png, .jpeg, .heic]
        panel.prompt = UIText.importMedia
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK else { return }
            self?.importSelected(panel.urls)
        }
    }

    /// 只碰用户在面板里选中的文件；读身份可能要等外接盘的授权，所以排到素材的门上（见 MediaImport）。
    func importSelected(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        let saves = queue.saves
        saves.begin()
        model.importMedia(urls, into: engine, onSlow: { [weak self] in
            self?.showWaitingDisk()
        }, completion: { [weak self] out in
            let write = SaveStatus.result(of: out)
            saves.end(write) // 编辑器已经关了也记：开了头就要落定
            guard let self else { return }
            self.clearWaitingDisk()
            if case .unsaved = write { return } // 横幅由保存状态弹
            if !out.failed.isEmpty {
                self.banner.show(UIText.importFailed(out.failed), tone: .error)
            } else if !out.skipped.isEmpty {
                self.banner.show(UIText.importSkipped(out.skipped.count))
            }
        })
    }

    /// 顶栏跟着保存状态走；红着的「保存失败」点一下重新弹出原因。
    func watchSaves() {
        saveState.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(showSaveFailure)))
        queue.saves.observe { [weak self] lost in
            DispatchQueue.main.async { self?.showSaveState(lost) }
        }
    }

    /// `lost`：刚落定的一笔没存进去，横幅上说的话。后一笔写成了也不收：丢了一步，等用户自己关掉。
    private func showSaveState(_ lost: String?) {
        let title = queue.saves.title
        saveState.stringValue = title
        saveState.textColor = title == UIText.saveFailed ? Theme.destructive : Theme.muted
        if let lost { banner.show(lost, tone: .error) }
    }

    @objc private func showSaveFailure() {
        if let why = queue.saves.failure { banner.show(why, tone: .error) }
    }

    func showWaitingDisk() {
        guard banner.message != UIText.waitingDiskMedia else { return }
        banner.show(UIText.waitingDiskMedia, actionTitle: UIText.openPrivacySettings) { openPrivacySettings() }
    }

    func clearWaitingDisk() {
        if banner.message == UIText.waitingDiskMedia, model.mediaGate.pending == 0 { banner.dismiss() }
    }
}
