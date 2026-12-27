// 编辑页的预览：媒体线 PreviewController 的 player 挂在 AVPlayerLayer 上。标题是合成里的一层（媒体线的合成器），
// 预览不另叠图层。打开作品先贴封面帧（V1 定法），合成出第一帧再换成播放器的画面；文档变了重新组装，停在原来的位置。同一时刻只组装一份：组装中又变了，
// 做完再来一次（只追最新）。只在打开作品时建，首页冷启动不碰它。时间线点刻度尺定位（seek），空格播放暂停；
// 播放中每秒报 30 次当前时间，时间线的播放头跟着走。播放期间占着前台（ForegroundActivity，开着自动采用时
// Agent 的建议排队），停下（暂停、放到头、定位）就放。
import AppKit
import AVFoundation
import Kernel
import Media

@MainActor
final class PreviewPane: FillView {
    private let controller = PreviewController()
    private let builder: CompositionBuilder
    private let playerLayer: AVPlayerLayer
    private let coverLayer = CALayer()
    private let message = Theme.label("", size: 13, color: Theme.subtle)
    private var building = false
    private var nextPreview: (draft: Int64?, at: Ticks?)?
    /// 已离开编辑页：在途的组装做完也不再换上。
    private var closed = false
    /// 每次换上的合成出了画面后调（测试模式下报给冒烟脚本）。
    var onShown: (@MainActor () -> Void)?
    /// 播放中当前时间走了（每秒 30 次），时间线的播放头跟着走。
    var onTime: (@MainActor (Ticks) -> Void)?
    private var timeObserver: Any?
    private var rateObservation: NSKeyValueObservation?
    private var playing: ForegroundActivity.Token?

    init(catalog: SourceCatalog) {
        builder = CompositionBuilder(catalog: catalog)
        playerLayer = AVPlayerLayer(player: controller.player)
        super.init(frame: .zero)
        color = Theme.background
        translatesAutoresizingMaskIntoConstraints = false
        playerLayer.videoGravity = .resizeAspect
        coverLayer.contentsGravity = .resizeAspect
        coverLayer.isHidden = true
        layer?.addSublayer(playerLayer)
        layer?.addSublayer(coverLayer)
        addSubview(message)
        NSLayoutConstraint.activate([
            message.centerXAnchor.constraint(equalTo: centerXAnchor),
            message.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setAccessibilityLabel(UIText.previewPlaceholder)
        // 速率可能在别的线程变（放到头）：回主线程再看
        rateObservation = controller.player.observe(\.rate) { @Sendable [weak self] _, _ in
            Task { @MainActor in self?.syncPlaying() }
        }
        timeObserver = controller.player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30),
                                                                 queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.controller.player.rate != 0 else { return }
                self.onTime?(self.controller.currentTime)
            }
        }
    }
    required init?(coder: NSCoder) { fatalError("不用 nib") }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        coverLayer.frame = bounds
        CATransaction.commit()
    }

    /// 先贴的封面帧（上次回首页时存的）。播放器出了画面就收起。
    func showCover(_ jpeg: Data?) {
        guard let jpeg, let image = NSImage(data: jpeg), playerLayer.player?.currentItem == nil else { return }
        coverLayer.contents = image
        coverLayer.isHidden = false
        LaunchProbe.shared.presented("cover_shown", on: self)
    }

    /// 文档变了（或刚打开）：重新组装、换上，停在原来的位置。文档副本只在组装时用。
    func refresh(_ engine: Engine, draft: Int64? = nil, at: Ticks? = nil) {
        guard !closed else { return }
        if building {
            nextPreview = (draft, at)
            return
        }
        building = true
        Task { @MainActor in
            do {
                let document: Document
                if let draft {
                    guard let suggestion = try await engine.draft(draft)?.document else {
                        throw KernelError.invalid("建议预览已不可用")
                    }
                    document = suggestion
                } else {
                    document = await engine.document()
                }
                let timeline = try await builder.build(document)
                if closed || nextPreview != nil {
                    // 已离开或视图已有更新的预览请求
                } else if timeline.duration > 0 {
                    try await controller.load(timeline, at: at ?? controller.currentTime)
                    show(nil)
                    LaunchProbe.shared.presented("real_frame", on: self) { [playerLayer] in playerLayer.isReadyForDisplay }
                    onShown?()
                } else {
                    controller.player.replaceCurrentItem(with: nil)
                    show(UIText.previewEmpty)
                }
            } catch {
                show(UIText.previewFailed("\(error)"))
            }
            building = false
            if let nextPreview {
                self.nextPreview = nil
                refresh(engine, draft: nextPreview.draft, at: nextPreview.at)
            }
        }
    }

    /// 播放头在哪（回首页、退出时取封面帧按它，见 CoverFrame）。
    var currentTime: Ticks { controller.currentTime }

    /// 拖播放头、点刻度尺：定位到 `t`（定位在飞时只追最新的）。
    func seek(to t: Ticks) {
        controller.pause()
        controller.scrub(to: t)
    }

    /// 空格：播放或暂停。
    func togglePlay() {
        guard controller.player.currentItem != nil else { return }
        if controller.player.rate == 0 { controller.play() } else { controller.pause() }
    }

    /// 在播就占着前台，停了就放。
    private func syncPlaying() {
        if controller.player.rate != 0, !closed {
            if playing == nil { playing = ForegroundActivity.shared.begin("预览播放") }
        } else {
            playing?.release()
            playing = nil
        }
    }

    /// 离开编辑页：放掉播放项（解码器、文件）和前台占用。
    func tearDown() {
        closed = true
        if let timeObserver { controller.player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        rateObservation?.invalidate()
        rateObservation = nil
        playing?.release()
        playing = nil
        controller.pause()
        controller.player.replaceCurrentItem(with: nil)
    }

    private func show(_ text: String?) {
        coverLayer.isHidden = true
        message.stringValue = text ?? ""
        message.isHidden = text == nil
    }
}
