// 导出（S5）：顶栏的「导出」按钮。点了弹存储面板，默认放在「影片/剪辑Agent」，名字是作品名加时间；原画质（能纯剪切
// 就纯剪切，不能才重编码）。选好后在后台导出，主线程不碰；顶栏显示进度，按钮变成「取消导出」。
//
// - 不写到原片上（不变量第 2 条）：选到已登记的素材，或者在面板里对已有的文件点了「替换」，都由 `Exporter` 开工前
//   拒绝（M-4b，界面和 Agent 只在那一处拦），原文件不碰；报错直接用它的说明文字，界面不另编。导到一半出错或取消，
//   只删导出自己的私有目录，输出路径上的东西不动。
// - 导出期间拿一个前台令牌「导出」：开着自动采用时，Agent 的建议排队，导完再并进来。
// - 导出期间一直拿着开始那一刻的文档副本（组装、取原片都要用）。这期间你再改作品，内核会整份复制一次（#138），
//   只一次；导出的就是按下那一刻的作品。
// - 离开编辑页、退出时取消（`cancel`）。
import AppKit
import Kernel
import Media
import UniformTypeIdentifiers

@MainActor
final class ExportControl: NSStackView {
    enum Outcome: Equatable {
        case done(URL)
        case failed(String)
        case cancelled
    }

    private let engine: Engine
    private let exporter: Exporter
    /// 作品名（默认文件名用；改名后编辑页更新它）。
    var workName: String
    private let bar = NSProgressIndicator()
    private let status = Theme.label("", size: 12, color: Theme.muted)
    private var button: NSButton!
    private var job: Task<ExportSummary, Error>?
    /// 导完（成没成）报给编辑页，由它出横幅。
    var onFinish: (@MainActor (Outcome) -> Void)?

    var isRunning: Bool { job != nil }

    init(engine: Engine, catalog: SourceCatalog, workName: String) {
        self.engine = engine
        exporter = Exporter(catalog: catalog)
        self.workName = workName
        super.init(frame: .zero)
        button = Theme.primaryButton(UIText.export, target: self, action: #selector(clicked(_:)))
        bar.style = .bar
        bar.isIndeterminate = false
        bar.minValue = 0
        bar.maxValue = 1
        bar.controlSize = .small
        bar.widthAnchor.constraint(equalToConstant: 120).isActive = true
        spacing = 8
        for v in [status, bar, button!] { addArrangedSubview(v) }
        showIdle()
    }
    required init?(coder: NSCoder) { fatalError("不用 nib") }

    @objc private func clicked(_ sender: Any?) {
        if isRunning { cancel() } else { choose() }
    }

    /// 存储面板：默认「影片/剪辑Agent/<作品名>-<时间>.mp4」。选到已有的文件、点了「替换」，也交给导出去拒绝。
    private func choose() {
        guard let window else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie, .quickTimeMovie]
        panel.canCreateDirectories = true
        panel.prompt = UIText.export
        panel.nameFieldStringValue = UIText.exportFileName(workName, at: Date())
        panel.directoryURL = try? WorkExporter.defaultFolder()
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in _ = await self?.export(to: url) }
        }
    }

    /// 导出到 `url`，导完才返回（测试钩子也走这里，给的是外盘临时目录里的路径）。
    func export(to url: URL) async -> Outcome {
        guard !isRunning else { return .failed(UIText.exportBusy) }
        let token = ForegroundActivity.shared.begin(UIText.exportActivity)
        defer { token.release() } // 出错、取消也放
        let engine = engine, exporter = exporter
        let progress: @Sendable (Double) -> Void = { [weak self] p in
            Task { @MainActor in self?.showRunning(p) }
        }
        let job = Task.detached {
            try await exporter.export(await engine.exportDocument(), to: url, progress: progress)
        }
        self.job = job
        showRunning(0)
        let outcome: Outcome
        do {
            _ = try await job.value
            outcome = .done(url)
        } catch is CancellationError {
            outcome = .cancelled
        } catch {
            outcome = .failed(Self.reason(error))
        }
        self.job = nil
        showIdle()
        onFinish?(outcome)
        return outcome
    }

    /// 取消正在做的导出（没在导就什么都不做）。
    func cancel() { job?.cancel() }

    /// 退出时用：取消，并给一个等它收拾完（删掉导出自己的私有目录）的任务。没在导就是 nil。
    func cancelBeforeQuit() -> Task<Void, Never>? {
        guard let job else { return nil }
        job.cancel()
        return Task.detached { _ = try? await job.value }
    }

    /// 导出说的原因：媒体层的错误直接用它的说明文字。
    private static func reason(_ error: Error) -> String {
        switch error as? MediaError {
        case .unreadable(let s)?, .noMedia(let s)?, .invalid(let s)?, .unsupported(let s)?, .failed(let s)?: s
        case nil: (error as? LocalizedError)?.errorDescription ?? "\(error)"
        }
    }

    private func showRunning(_ fraction: Double) {
        guard isRunning else { return } // 导完以后才到的进度不要
        bar.isHidden = false
        status.isHidden = false
        bar.doubleValue = fraction
        status.stringValue = UIText.exportRunning(fraction)
        button.title = UIText.exportCancel
        button.toolTip = UIText.exportCancel
        setAccessibilityLabel(status.stringValue)
    }

    private func showIdle() {
        bar.isHidden = true
        status.isHidden = true
        button.title = UIText.export
        button.toolTip = UIText.export
        setAccessibilityLabel(nil)
    }
}
