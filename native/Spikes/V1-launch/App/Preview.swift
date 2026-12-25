// 预览：后台开素材、搭合成描述；主线程交给 AVPlayer，精确定位到播放头那一帧。
import AppKit
import AVFoundation

/// 在后台线程开素材、按工程搭 AVMutableComposition（设计决定第 5 条：预览是播一份合成描述）。
final class MediaLoader {
    let project: Project
    private(set) var composition: AVComposition?
    private(set) var failure: String?
    /// AVAssetTrack 对所属素材是弱引用：素材对象得一直留着，否则往合成里插片段会报 -11800/-12780。
    private var assets: [AVURLAsset] = []
    var onReady: ((AVComposition) -> Void)? {
        didSet { if let c = composition { onReady?(c) } }
    }

    init(project: Project) { self.project = project }

    func start() {
        let project = self.project
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let (comp, assets) = try await MediaLoader.build(project)
                await MainActor.run { self?.assets = assets; self?.deliver(comp, nil) }
            } catch {
                await MainActor.run { self?.deliver(nil, "\(error)") }
            }
        }
    }

    private func deliver(_ comp: AVComposition?, _ err: String?) {
        failure = err
        if let err { Marks.shared.set("media_error", err) }
        composition = comp
        if let comp { onReady?(comp) }
    }

    static func build(_ project: Project) async throws -> (AVComposition, [AVURLAsset]) {
        var videoTracks: [Int: AVAssetTrack] = [:]
        var audioTracks: [Int: AVAssetTrack] = [:]
        var assets: [AVURLAsset] = []
        for m in project.media {
            let asset = AVURLAsset(url: URL(fileURLWithPath: m.path))
            assets.append(asset)
            async let v = asset.loadTracks(withMediaType: .video)
            async let a = asset.loadTracks(withMediaType: .audio)
            videoTracks[m.id] = try await v.first
            audioTracks[m.id] = try await a.first
        }
        Marks.shared.mark("asset_loaded")
        let comp = AVMutableComposition()
        let ts = CMTimeScale(ticksPerSecond)
        for track in project.tracks where track.kind != .text {
            let mediaType: AVMediaType = track.kind == .video ? .video : .audio
            guard let ct = comp.addMutableTrack(withMediaType: mediaType, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { continue }
            var cursor: Int64 = 0
            for clip in track.clips {
                let src = track.kind == .video ? videoTracks[clip.media] : audioTracks[clip.media]
                guard let src else { continue }
                if clip.start > cursor {
                    ct.insertEmptyTimeRange(CMTimeRange(start: CMTime(value: cursor, timescale: ts),
                                                        duration: CMTime(value: clip.start - cursor, timescale: ts)))
                }
                try ct.insertTimeRange(CMTimeRange(start: CMTime(value: clip.sourceIn, timescale: ts),
                                                   duration: CMTime(value: clip.duration, timescale: ts)),
                                       of: src, at: CMTime(value: clip.start, timescale: ts))
                cursor = clip.end
            }
        }
        Marks.shared.mark("comp_built")
        return (comp, assets)
    }
}

final class PreviewView: NSView {
    let playerLayer = AVPlayerLayer()
    let posterLayer = CALayer()
    let timecode = NSTextField(labelWithString: "00:00:00:00")

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        posterLayer.contentsGravity = .resizeAspect
        playerLayer.videoGravity = .resizeAspect
        layer?.addSublayer(posterLayer)
        layer?.addSublayer(playerLayer)
        timecode.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        timecode.textColor = .secondaryLabelColor
        timecode.translatesAutoresizingMaskIntoConstraints = false
        addSubview(timecode)
        NSLayoutConstraint.activate([
            timecode.centerXAnchor.constraint(equalTo: centerXAnchor),
            timecode.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        let r = bounds.insetBy(dx: 0, dy: 12).offsetBy(dx: 0, dy: 10)
        playerLayer.frame = r
        posterLayer.frame = r
        CATransaction.commit()
    }
}

/// 播放器状态机：合成描述到 → 交给播放器 → 可播放 → 精确定位 → 图层有画面。
final class PreviewController {
    let player = AVPlayer()
    let view: PreviewView
    private var target = CMTime.zero
    private var statusObs: NSKeyValueObservation?
    private var displayObs: NSKeyValueObservation?
    private var seekDone = false
    private var reported = false
    private var seeking = false
    var onFrame: (() -> Void)?

    init(view: PreviewView) {
        self.view = view
        player.actionAtItemEnd = .pause
        view.playerLayer.player = player
        displayObs = view.playerLayer.observe(\.isReadyForDisplay, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.check() }
        }
    }

    func showPoster(_ jpeg: Data) {
        guard let src = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return }
        view.posterLayer.contents = img
    }

    func load(_ comp: AVComposition, at ticks: Int64) {
        target = CMTime(value: ticks, timescale: CMTimeScale(ticksPerSecond))
        setTimecode(ticks)
        let item = AVPlayerItem(asset: comp)
        statusObs = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            DispatchQueue.main.async { if item.status == .readyToPlay { self?.seek() } }
            if item.status == .failed { Marks.shared.set("item_error", "\(String(describing: item.error))") }
        }
        player.replaceCurrentItem(with: item)
        Marks.shared.mark("item_attached")
    }

    private func seek() {
        guard !seeking else { return }
        seeking = true
        Marks.shared.mark("item_ready")
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            DispatchQueue.main.async {
                Marks.shared.mark("seek_done")
                Marks.shared.set("seek_finished", finished)
                self?.seekDone = true
                self?.check()
            }
        }
    }

    private func check() {
        guard seekDone, !reported, view.playerLayer.isReadyForDisplay else { return }
        reported = true
        Marks.shared.mark("preview_frame")
        Marks.shared.set("preview_time_s", CMTimeGetSeconds(player.currentTime()))
        onFrame?()
    }

    func setTimecode(_ ticks: Int64) {
        let fps: Int64 = 30
        let frames = ticks * fps / ticksPerSecond
        let s = frames / fps
        view.timecode.stringValue = String(format: "%02lld:%02lld:%02lld:%02lld", s / 3600, s / 60 % 60, s % 60, frames % fps)
    }
}
